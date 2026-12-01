#!/bin/sh
# Universal PulseAudio guard: keep audio output off one specific broken
# HDMI/DisplayPort monitor, identified by its EDID hardware ID rather than by
# its human-readable name.
#
# Portable to another machine: set BAD_MONITOR_ID in the companion config file
# (see below). The fallback output is chosen dynamically, so no sink name is
# hard-coded.

CONF="${XDG_CONFIG_HOME:-$HOME/.config}/pulse/monitor-audio-guard.conf"
[ -r "$CONF" ] && . "$CONF"

BAD_MONITOR_ID="${BAD_MONITOR_ID:-}"
BAD_MONITOR_NAME="${BAD_MONITOR_NAME:-}"

PULSE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/pulse"

# Print "<manufacture_id>:<product_id>|<monitor_name>" for each connected
# monitor that exposes a valid ALSA ELD (the kernel's EDID-derived audio info).
eld_monitors() {
    for f in "/proc/asound/card*/eld#*"; do
        [ -f "$f" ] || continue
        awk '
            $1 == "monitor_present" { mp = $2 }
            $1 == "eld_valid"       { ev = $2 }
            $1 == "manufacture_id"  { man = $2 }
            $1 == "product_id"      { prod = $2 }
            $1 == "monitor_name"    { name = $0; sub(/^[^ \t]+[ \t]+/, "", name) }
            END {
                if (mp == 1 && ev == 1 && man != "" && prod != "")
                    printf "%s:%s|%s\n", man, prod, name
            }
        ' "$f"
    done
}

list_monitors() {
    eld_monitors | while IFS='|' read -r id name; do
        printf '%-18s %s\n' "$id" "$name"
    done
}

# Names of the monitor(s) matching the configured hardware ID (or name).
bad_monitor_names() {
    [ -n "$BAD_MONITOR_ID$BAD_MONITOR_NAME" ] || return 0
    eld_monitors | while IFS='|' read -r id name; do
        if [ -n "$BAD_MONITOR_ID" ]; then
            [ "$id" = "$BAD_MONITOR_ID" ] && printf '%s\n' "$name"
        else
            [ "$name" = "$BAD_MONITOR_NAME" ] && printf '%s\n' "$name"
        fi
    done
}

# "index name" for PulseAudio sinks belonging to one of the given monitor names.
bad_sink_records() {
    names="$1"
    [ -n "$names" ] || return 0
    pactl -f json list sinks 2>/dev/null | jq -r --arg names "$names" '
        ($names | split("\n") | map(select(length > 0))) as $nl
        | .[]
        | select((.properties["alsa.name"] // "") as $a | ($nl | index($a)) != null)
        | "\(.index) \(.name)"
    '
}

sink_usable() {
    pactl -f json list sinks 2>/dev/null | jq -e --arg n "$1" '
        .[]
        | select(.name == $n)
        | . as $s
        | ($s.ports // []) as $p
        | if ($p | length) == 0 then true
          else (($p[] | select(.name == $s.active_port) | .availability)
                != "not available")
          end
    ' >/dev/null 2>&1
}

# PulseAudio remembers the last default sink in its own config dir. Use it as
# a graceful preference, but only if it is usable and not a bad monitor.
saved_default() {
    for f in "$PULSE_DIR"/*-default-sink; do
        [ -f "$f" ] || continue
        v=$(cat "$f" 2>/dev/null)
        [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    done
    return 0
}

# Pick a usable, non-bad sink. Prefer non-HDMI/DP outputs (internal analog,
# Bluetooth, ...) and then the highest port priority. No name is hard-coded.
pick_fallback() {
    bad="$1"
    bad_json=$(printf '%s\n' "$bad" | jq -R . | jq -s .)
    pactl -f json list sinks 2>/dev/null | jq -r --argjson bad "$bad_json" '
        .[]
        | . as $s
        | ($s.ports // []) as $p
        | (if ($p | length) == 0 then null
           else ($p[] | select(.name == $s.active_port)) end) as $port
        | (if $port == null then "available" else $port.availability end) as $avail
        | select($avail != "not available")
        | select((.name as $n | $bad | index($n)) == null)
        | (if $port == null then 0
           else (($port.type // "") | test("^(HDMI|DisplayPort)$"; "i")) end) as $hdmi
        | (if $port == null then 0 else ($port.priority // 0) end) as $prio
        | "\(if $hdmi then 1 else 0 end) \($prio) \($s.name)"
    ' | sort -k1,1n -k2,2nr | head -n 1 | awk '{print $3}'
}

LAST_GOOD=""

fix() {
    bad_names=$(bad_monitor_names)
    records=$(bad_sink_records "$bad_names")
    bad_idx=$(printf '%s\n' "$records" | awk 'NF { print $1 }')
    bad=$(printf '%s\n' "$records" | awk 'NF { print $2 }')

    cur=$(pactl get-default-sink 2>/dev/null)

    # Remember the last usable default that is not the bad monitor.
    if [ -n "$cur" ] && [ "$cur" != "auto_null" ]; then
        is_bad=0
        for b in $bad; do
            if [ "$cur" = "$b" ]; then is_bad=1; break; fi
        done
        if [ "$is_bad" -eq 0 ] && sink_usable "$cur"; then
            LAST_GOOD="$cur"
        fi
    fi

    [ -n "$bad" ] || return 0

    # Choose a target output: last good -> saved default -> best usable sink.
    fb=""
    if [ -n "$LAST_GOOD" ] && sink_usable "$LAST_GOOD"; then
        fb="$LAST_GOOD"
    fi
    if [ -z "$fb" ]; then
        sd=$(saved_default)
        if [ -n "$sd" ]; then
            is_bad=0
            for b in $bad; do
                if [ "$sd" = "$b" ]; then is_bad=1; break; fi
            done
            if [ "$is_bad" -eq 0 ] && sink_usable "$sd"; then
                fb="$sd"
            fi
        fi
    fi
    [ -n "$fb" ] || fb=$(pick_fallback "$bad")
    [ -n "$fb" ] || return 0

    # Move any stream already playing on the bad monitor's sink.
    # "pactl list short sink-inputs" reports the sink *index* in field 2.
    pactl list short sink-inputs 2>/dev/null \
        | while read -r id sid _; do
            for bi in $bad_idx; do
                if [ "$sid" = "$bi" ]; then
                    pactl move-sink-input "$id" "$fb" 2>/dev/null || true
                    break
                fi
            done
        done

    # If the bad monitor is the default output, put the default back.
    for b in $bad; do
        if [ "$cur" = "$b" ]; then
            pactl set-default-sink "$fb" 2>/dev/null || true
            LAST_GOOD="$fb"
            break
        fi
    done
}

case "${1:-}" in
    --list|-l)
        list_monitors
        exit 0
        ;;
esac

# Handle the current state, then react to PulseAudio events.
# Only react to sink/sink-input/server events. Ignoring "client" events is
# important: the pactl calls in fix() create short-lived clients, and reacting
# to those would create an endless feedback loop.
fix
pactl subscribe 2>/dev/null | while read -r _evt _what _on obj _rest; do
    case "$obj" in
        sink|sink-input|server) fix ;;
    esac
done
