#!/bin/bash
# install.sh — install cmas-pws-5g-dragonos (bin links + serial state dir).
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"

if [ "$(id -u)" -ne 0 ]; then
  echo "error: install.sh must run as root (try: sudo $0)" >&2
  exit 1
fi

echo "==> checking requirements"
command -v python3 >/dev/null || { echo "error: python3 missing"; exit 1; }
[ -f "$HERE/config/gnb_cmas.yml.template" ] || { echo "error: config/gnb_cmas.yml.template missing"; exit 1; }
[ -f "$HERE/scripts/gen_cmas_config.py" ] || { echo "error: scripts/gen_cmas_config.py missing"; exit 1; }
# OCUDU gNB: accept the source-build wrapper, the DragonOS deb, or a build tree
if [ -x /usr/local/bin/ocudu-gnb ]; then
  echo "   found OCUDU gNB: /usr/local/bin/ocudu-gnb"
elif [ -x /usr/bin/gnb ]; then
  echo "   found OCUDU gNB: /usr/bin/gnb"
elif [ -x /usr/src/ocudu/build/apps/gnb/gnb ]; then
  echo "   found OCUDU gNB: /usr/src/ocudu/build/apps/gnb/gnb"
else
  echo "warning: no OCUDU gNB found (looked: /usr/local/bin/ocudu-gnb, /usr/bin/gnb, /usr/src/ocudu/build/apps/gnb/gnb) — install OCUDU first"
fi
# Ella Core: accept either the source build or the DragonOS deb
if [ -x /usr/src/ella-core/ella-core ]; then
  echo "   found Ella Core: /usr/src/ella-core/ella-core (source layout)"
elif [ -x /usr/bin/ella-core ]; then
  echo "   found Ella Core: /usr/bin/ella-core (deb layout)"
else
  echo "warning: no Ella Core found (looked: /usr/src/ella-core/ella-core, /usr/bin/ella-core) — install Ella Core first"
fi
# HackRF path (optional): warn only
if ! python3 -c "import zmq, numpy" 2>/dev/null; then
  echo "warning: python3 zmq/numpy not found (only needed for the HackRF ZMQ backend)"
fi
command -v hackrf_transfer >/dev/null || echo "warning: hackrf_transfer not found (only needed for the HackRF ZMQ backend)"

echo "==> making scripts executable"
chmod +x "$HERE"/bin/* "$HERE"/scripts/*.py "$HERE"/scripts/*.sh "$HERE"/hackrf/*.sh "$HERE"/hackrf/*.py

echo "==> linking bin scripts into /usr/local/bin"
for f in "${HERE}"/bin/cmas5g-*; do
  # skip backups and the sourced common library
  case "$(basename "$f")" in
    *.*|cmas5g-common) continue ;;
  esac
  ln -sf "$f" "/usr/local/bin/$(basename "$f")"
done

echo "==> creating serial-number state dir"
mkdir -p /var/lib/cmas-pws-5g

echo "==> quick self-test of the generator"
# keep the self-test out of the real serial state
CMAS_SERIAL_STATE=/tmp/cmas_install_serial_test python3 "$HERE/scripts/gen_cmas_config.py" \
  -t test -m "install self test" -o /tmp/cmas_install_test.yml >/dev/null
grep -q "sib_mapping: 8" /tmp/cmas_install_test.yml && echo "   generator OK (SIB8 scheduled)"
grep -q "message_id: 4378" /tmp/cmas_install_test.yml && echo "   generator OK (message id 4378)"
rm -f /tmp/cmas_install_test.yml /tmp/cmas_install_serial_test

echo
echo "installed. Try:  sudo cmas5g-test   # safe test suite (no RF, no hardware needed)"
echo "live on-air test alert:  sudo cmas5g-test-alert   # TRANSMITS — Faraday cage required"
echo "HackRF .bin workflow:  sudo cmas5g-generate-bin   # capture 30 s to .bin"
echo "                       sudo cmas5g-transmit-bin <file.bin>   # TX on HackRF"
echo "note: commands symlink to $HERE — do not move or delete this checkout."
