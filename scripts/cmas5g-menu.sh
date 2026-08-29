#!/bin/bash
#
# scripts/cmas5g-menu.sh - interactive 5G CMAS/ETWS base-station menu (NR SA)
#
# 5G counterpart of the 4G cmas4g-menu; same layout and key bindings.  All
# settings persist in /var/lib/cmas-pws-5g/state and are applied to a generated
# gNB config by cmas5g-start.  Run as root (it re-execs itself with sudo).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
# bin/cmas5g-common itself sources scripts/cmas5g_common.sh — one source line only.
source "$PROJECT_ROOT/bin/cmas5g-common"

CMAS5G_START="$PROJECT_ROOT/bin/cmas5g-start"
CMAS5G_STOP="$PROJECT_ROOT/bin/cmas5g-stop"
CMAS5G_VERIFY="$PROJECT_ROOT/bin/cmas5g-verify"

# Re-exec under sudo if not root.
if [ "$(id -u)" -ne 0 ]; then
    exec sudo -E "$0" "$@"
fi

MENU_WIDTH=62

press_enter() { read -rp "Press Enter to continue ..." _ || true; }

# ---------------------------------------------------------------------------
# UI helpers
# ---------------------------------------------------------------------------
menu_header() {
    local title="$1" pad lpad rpad
    clear 2>/dev/null || true
    pad=$((MENU_WIDTH - ${#title})); lpad=$((pad / 2)); rpad=$((pad - lpad))
    printf "\n%b\n" "${CYAN}╔$(printf '═%.0s' $(seq $((MENU_WIDTH + 2))))╗${NC}"
    printf "%b\n" "${CYAN}║${NC} $(printf "%${lpad}s" "")${YELLOW}${title}${NC}$(printf "%${rpad}s" "") ${CYAN}║${NC}"
    printf "%b\n" "${CYAN}╚$(printf '═%.0s' $(seq $((MENU_WIDTH + 2))))╝${NC}"
    printf "%b\n" "${RED}Transmit only inside a Faraday cage, with authorization.${NC}"
}

menu_section() { printf "%b\n" "${BLUE}  ── $1 ──${NC}"; }

state_word() { [ "$1" = "up" ] && printf "%b" "${GREEN}running${NC}" || printf "%b" "${RED}stopped${NC}"; }

# tail -f a log; Ctrl-C kills tail but not the menu itself.
follow_log() {
    local f="$1" n="${2:-80}"
    if [ ! -f "$f" ]; then
        note_warn "No log yet: $f"
        press_enter
        return
    fi
    trap '' INT
    ( trap - INT; exec tail -n "$n" -f "$f" )
    trap - INT
}

# Notes: coloured on screen AND appended to the history log.
note_ok()   { printf "%b\n" "${GREEN}[✓]${NC} $*"; log_cmd "ok $*"; }
note_warn() { printf "%b\n" "${YELLOW}[!]${NC} $*"; log_cmd "warn $*"; }
note_err()  { printf "%b\n" "${RED}[✗]${NC} $*"; log_cmd "err $*"; }

# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------
show_status() {
    local ella=down gnb=down hrf=down n2 type msg serial kind rf_mode
    n2="${RED}no${NC}"
    is_ella_running && ella=up
    is_gnb_running && gnb=up
    is_hackrf_running && hrf=up
    [ "$gnb" = "up" ] && grep -q "N2: Connection to AMF" "$CMAS_GNB_STDOUT" 2>/dev/null && n2="${GREEN}connected${NC}"
    type=$(state_get TYPE); msg=$(state_get MESSAGE); serial=$(serial_current "$type"); kind=$(cmas5g_kind "$type")
    rf_mode=$(state_get RF_MODE)

    printf "\n%b\n" "${BLUE}STATUS${NC}"
    printf "  %-11s %b\n" "Services" \
        "Core $(state_word $ella)  ·  gNB $(state_word $gnb)  ·  N2 $n2  ·  HackRF $(state_word $hrf)"
    # validate the state value before echoing it: a poisoned RF_MODE must not
    # be displayed raw as if it were a real backend
    if cmas5g_rf_mode_valid "$rf_mode"; then
        printf "  %-11s %s\n" "RF backend" "$(cmas5g_rf_label "$rf_mode")"
    else
        printf "  %-11s %b\n" "RF backend" "${RED}invalid value in state — fix with option 8${NC}"
    fi
    cmas5g_status_line
    printf "  %-11s %s [%s]\n" "Alert" "$(cmas5g_type_label "$type")" "$kind"
    printf "  %-11s update count %s (10-bit, auto-increments each broadcast)\n" "Serial" "$serial"
    printf "  %-11s \"%s\"\n\n" "Message" "$msg"
}

# ---------------------------------------------------------------------------
# Broadcast control
# ---------------------------------------------------------------------------
start_broadcast() {
    menu_section "START BROADCAST"
    if "$CMAS5G_START"; then
        note_ok "Broadcast started: $(cmas5g_type_label "$(state_get TYPE)")."
    else
        note_err "Start failed - check option 9 (logs)."
    fi
    press_enter
}

stop_broadcast() {
    menu_section "STOP BROADCAST"
    if "$CMAS5G_STOP"; then
        note_ok "Broadcast stopped."
    else
        note_err "Stop reported an error - check option 9 (logs)."
    fi
    press_enter
}

# ---------------------------------------------------------------------------
# Alert settings
# ---------------------------------------------------------------------------
change_message() {
    menu_section "CHANGE ALERT MESSAGE"
    local msg err
    printf "Current: \"%s\"\n\n" "$(state_get MESSAGE)"
    read -rp "New message (GSM-7 charset): " msg || { echo; press_enter; return; }
    if [ -z "$msg" ]; then echo "No change."; press_enter; return; fi
    # -s 0: explicit serial, so this validation run does not bump the counter.
    if err=$(python3 "$PROJECT_ROOT/scripts/gen_cmas_config.py" \
         -t "$(state_get TYPE)" -m "$msg" -s 0 \
         --band "$(state_get BAND)" --dl-arfcn "$(state_get DL_ARFCN)" \
         --bw "$(state_get BW)" --scs "$(state_get SCS)" --srate "$(state_get SRATE)" \
         --plmn "$(state_get PLMN)" --rf-mode "$(state_get RF_MODE)" \
         -o /tmp/cmas5g_validate.yml 2>&1 >/dev/null); then
        state_set MESSAGE "$msg"
        note_ok "Message updated. Restart the broadcast to apply (option 1)."
    else
        note_err "Rejected: $(echo "$err" | tail -1)"
    fi
    rm -f /tmp/cmas5g_validate.yml
    press_enter
}

change_type() {
    menu_section "CHANGE ALERT TYPE"
    local ch t=""
    echo "  CMAS (SIB8):"
    echo "    1) Presidential Alert (4370)"
    echo "    2) Extreme Alert (4371)"
    echo "    3) Severe Alert (4373)"
    echo "    4) AMBER Alert (4377)"
    echo "    5) RMT Test (4378)"
    echo "    6) Exercise Alert (4379)"
    echo "    7) Public Safety Alert (4383)"
    echo "  ETWS (SIB6+SIB7):"
    echo "    8) Earthquake (4352)"
    echo "    9) Tsunami (4353)"
    echo "   10) Earthquake + Tsunami (4354)"
    echo "   11) ETWS Test (4355)"
    echo "    0) Back"
    read -rp "Select (0-11): " ch || { echo; press_enter; return; }
    case "$ch" in
        1) t=presidential ;; 2) t=extreme ;; 3) t=severe ;; 4) t=amber ;;
        5) t=test ;; 6) t=exercise ;; 7) t=publicsafety ;;
        8) t=etws-quake ;; 9) t=etws-tsunami ;; 10) t=etws-quaketsunami ;;
        11) t=etws-test ;;
        0) return ;;
        *) echo "Invalid selection"; press_enter; return ;;
    esac
    state_set TYPE "$t"
    note_ok "Type set to $(cmas5g_type_label "$t"). Restart the broadcast to apply (option 1)."
    press_enter
}

serial_menu() {
    local ch type
    while true; do
        type=$(state_get TYPE)
        echo ""
        menu_section "SERIAL NUMBERS (TS 23.041)"
        printf "  Active alert:   %s [%s]\n" "$(cmas5g_type_label "$type")" "$(cmas5g_kind "$type")"
        printf "  Update counts:  %s\n" \
            "$([ -f "$CMAS5G_SERIAL_STATE" ] && paste -sd'  ' "$CMAS5G_SERIAL_STATE" || echo "none yet")"
        echo "  Serials are managed automatically: every Start/Restart bumps the"
        echo "  10-bit update number (0..1023, then wraps) for the current type"
        echo "  so phones treat it as new."
        echo "   1) Reset update counters"
        echo "   0) Back"
        read -rp "Select (0-1): " ch || { echo; return; }
        case "$ch" in
            1) rm -f "$CMAS5G_SERIAL_STATE"; note_ok "Update counters reset." ;;
            0) return ;;
            *) echo "Invalid selection" ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Cell / RF settings
# ---------------------------------------------------------------------------
change_plmn() {
    menu_section "CHANGE PLMN (MCC-MNC)"
    local plmn
    printf "Current: %s (enter as 5 digits, e.g. 00101 or 99970)\n\n" \
        "$(state_get PLMN)"
    read -rp "New PLMN: " plmn || { echo; press_enter; return; }
    if [ -z "$plmn" ]; then echo "No change."; press_enter; return; fi
    plmn=$(echo "$plmn" | tr -cd '0-9')
    if ! cmas5g_plmn_valid "$plmn"; then
        note_err "Invalid PLMN: must be exactly 5 digits (MCC 3 + MNC 2)."
        press_enter; return
    fi
    state_set PLMN "$plmn"
    note_ok "PLMN set to ${plmn:0:3}-${plmn:3:2}. Restart the broadcast to apply (option 1)."
    press_enter
}

change_rf_mode() {
    menu_section "CHANGE RF BACKEND"
    local cur bw band zmq_note ch cur_label
    cur=$(state_get RF_MODE); bw=$(state_get BW); band=$(state_get BAND)
    if cmas5g_zmq_bw_ok "$band" "$bw"; then
        zmq_note=""
    else
        zmq_note="${RED}(current ${bw} MHz too wide for HackRF ZMQ)${NC}"
    fi
    # validate the state value before echoing it raw
    if cmas5g_rf_mode_valid "$cur"; then
        cur_label="$(cmas5g_rf_label "$cur")"
    else
        cur_label="${RED}invalid value in state${NC}"
    fi
    printf "Current: %b %b\n\n" "$cur_label" "$zmq_note"
    echo "  1) USRP B210  (direct UHD)"
    echo "  2) HackRF One (ZMQ bridge, max $(cmas5g_band_zmq_max_bw "$band") MHz BW)"
    echo "  0) Back"
    read -rp "Select (0-2): " ch || { echo; press_enter; return; }
    case "$ch" in
        1) state_set RF_MODE uhd ;;
        2)
            if ! cmas5g_zmq_bw_ok "$band" "$bw"; then
                note_err "Cannot switch to ZMQ: ${band} ${bw} MHz exceeds the HackRF sample-rate limit."
                echo "Switch to a narrower bandwidth first (option 6)."
                press_enter; return
            fi
            state_set RF_MODE zmq
            ;;
        0) return ;;
        *) echo "Invalid selection"; press_enter; return ;;
    esac
    note_ok "RF backend set to $(cmas5g_rf_label "$(state_get RF_MODE)"). Restart the broadcast to apply (option 1)."
    press_enter
}

change_band() {
    menu_section "CHANGE BAND / FREQUENCY"
    local i=1 b zmq_note ch
    echo "Available bands:"
    for b in $(cmas5g_bands); do
        # the ZMQ sample-rate cap only matters when the ZMQ backend is active
        if [ "$(state_get RF_MODE)" = "zmq" ]; then
            zmq_note=" (ZMQ/HackRF: <=$(cmas5g_band_zmq_max_bw "$b") MHz)"
        else
            zmq_note=""
        fi
        printf "  %d) %s%s\n" "$i" "$(cmas5g_band_name "$b")" "$zmq_note"
        i=$((i+1))
    done
    printf "  %d) Custom dl_arfcn within current band\n" "$i"
    echo "  0) Back"
    read -rp "Select band (0-$i): " ch || { echo; press_enter; return; }
    [ "$ch" = "0" ] && return
    local bands_list n sel=""
    bands_list=$(cmas5g_bands)
    n=$(echo "$bands_list" | wc -l)
    if [ "$ch" -ge 1 ] && [ "$ch" -le "$n" ] 2>/dev/null; then
        sel=$(echo "$bands_list" | sed -n "${ch}p")
    elif [ "$ch" -eq "$((n+1))" ] 2>/dev/null; then
        change_arfcn_custom
        return
    else
        echo "Invalid selection"; press_enter; return
    fi

    # pick a bandwidth that is compatible with the current RF backend
    local bw_list bw cur_rf zmq_max
    bw_list=$(cmas5g_band_bw_options "$sel")
    cur_rf=$(state_get RF_MODE)
    if [ "$cur_rf" = "zmq" ]; then
        zmq_max=$(cmas5g_band_zmq_max_bw "$sel")
        bw_list=$(echo "$bw_list" | tr ' ' '\n' | awk -v m="$zmq_max" '$1<=m' | tr '\n' ' ')
        if [ -z "$bw_list" ]; then
            note_err "No bandwidths available for ${sel} in ZMQ/HackRF mode."
            echo "Switch to the USRP backend first (option 8)."
            press_enter; return
        fi
    fi

    echo "Bandwidth options (MHz): $bw_list"
    read -rp "Select bandwidth: " bw || { echo; press_enter; return; }
    if ! echo "$bw_list" | grep -qw "$bw"; then
        note_err "Invalid bandwidth for ${sel} in ${cur_rf} mode."
        press_enter; return
    fi

    local scs srate arfcn
    scs=$(cmas5g_default_scs "$sel")
    srate=$(cmas5g_default_srate "$sel" "$bw")
    arfcn=$(cmas5g_band_default_arfcn "$sel")

    state_set BAND "$sel"
    state_set DL_ARFCN "$arfcn"
    state_set BW "$bw"
    state_set SCS "$scs"
    state_set SRATE "$srate"
    note_ok "Band set to $(cmas5g_band_name "$sel") (${arfcn} / ${bw} MHz / ${scs} kHz)."
    echo "Restart the broadcast to apply (option 1)."
    press_enter
}

change_arfcn_custom() {
    menu_section "CUSTOM DL-ARFCN"
    local band a
    band=$(state_get BAND)
    printf "Current band: %s (range %s-%s, step %s)\n" \
        "$(cmas5g_band_name "$band")" \
        "$(cmas5g_band_arfcn_min "$band")" \
        "$(cmas5g_band_arfcn_max "$band")" \
        "$(cmas5g_band_arfcn_step "$band")"
    read -rp "New dl_arfcn: " a || { echo; press_enter; return; }
    if ! [[ "$a" =~ ^[0-9]+$ ]]; then
        note_err "Invalid ARFCN."; press_enter; return
    fi
    if ! cmas5g_arfcn_valid "$band" "$a"; then
        note_err "ARFCN $a is invalid for $band."; press_enter; return
    fi
    state_set DL_ARFCN "$a"
    note_ok "dl_arfcn set to $a ($(cmas5g_arfcn_mhz "$a") MHz). Restart the broadcast to apply (option 1)."
    press_enter
}

# ---------------------------------------------------------------------------
# Maintenance
# ---------------------------------------------------------------------------
view_logs() {
    local ch
    menu_section "VIEW LOGS (Ctrl-C stops following)"
    echo "  1) gNB      ($CMAS_GNB_LOG)"
    echo "  2) gNB out  ($CMAS_GNB_STDOUT)"
    echo "  3) Ella     ($ELLA_LOG)"
    echo "  4) History  ($CMAS5G_STATE_DIR/history.log)"
    echo "  0) Back"
    read -rp "Select (0-4): " ch || { echo; return; }
    case "$ch" in
        1) follow_log "$CMAS_GNB_LOG" 200 ;;
        2) follow_log "$CMAS_GNB_STDOUT" 50 ;;
        3) follow_log "$ELLA_LOG" 100 ;;
        4) follow_log "$CMAS5G_STATE_DIR/history.log" 50 ;;
        0) return ;;
        *) echo "Invalid selection"; press_enter ;;
    esac
}

usb_reset() {
    menu_section "RADIO RECOVERY (B2XX USB RESET)"
    local y was_up=""
    # gate BEFORE touching the gNB: with no B2xx attached there is nothing to
    # reset, so the gNB must not be stopped (this used to silently no-op the
    # scan while still bouncing the broadcast)
    if ! cmas_b2xx_present; then
        note_warn "no B2xx attached, nothing to reset"
        press_enter
        return
    fi
    echo "Re-enumerates the B2xx USB link (fixes degraded-streaming underflows)."
    read -rp "This briefly kills the gNB if running. Continue? [y/N] " y || { echo; press_enter; return; }
    [ "$y" = "y" ] || { press_enter; return; }
    is_gnb_running && was_up=1
    cmas_stop_gnb >/dev/null 2>&1
    cmas_usb_reset_b210
    # --yes: the restarted broadcast was already RF-confirmed when first
    # started; without it the cmas5g-start gate would read the menu's stdin
    # with its prompt hidden behind the output redirect
    if [ -n "$was_up" ] && "$CMAS5G_START" --yes >/dev/null 2>&1; then
        note_ok "gNB restarted."
    fi
    press_enter
}

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------
while true; do
    menu_header "CMAS/ETWS BASE STATION - 5G NR SA (OCUDU)"
    show_status

    menu_section "Broadcast"
    echo "   1) Start/Restart broadcast"
    echo "   2) Stop broadcast"
    menu_section "Alert"
    echo "   3) Change alert message"
    echo "   4) Change alert type"
    echo "   5) Serial numbers ..."
    menu_section "Cell / RF"
    echo "   6) Change band / frequency"
    echo "   7) Change PLMN (MCC-MNC)"
    echo "   8) Change RF backend"
    menu_section "Maintenance"
    echo "   9) View logs"
    echo "  10) Run generator tests"
    echo "  11) Verify status"
    echo "  12) Radio recovery (B2xx USB reset)"
    echo "   0) Exit"
    echo ""
    read -rp "Select option: " ch || { echo; exit 0; }

    case "$ch" in
        1) start_broadcast ;;
        2) stop_broadcast ;;
        3) change_message ;;
        4) change_type ;;
        5) serial_menu ;;
        6) change_band ;;
        7) change_plmn ;;
        8) change_rf_mode ;;
        9) view_logs ;;
        10) python3 "$PROJECT_ROOT/tests/test_gen_config.py"; press_enter ;;
        11) "$CMAS5G_VERIFY"; press_enter ;;
        12) usb_reset ;;
        0|q|Q) echo "Exiting menu (services keep running)."; exit 0 ;;
        *) echo "Invalid option"; press_enter ;;
    esac
done
