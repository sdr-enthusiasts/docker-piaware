#!/command/with-contenv bash
# shellcheck shell=bash

# Exit abnormally for any error
set -eo pipefail

# shellcheck disable=SC1091
source /scripts/healthcheck-common

# Set default exit code
EXITCODE=0

# Get list of flightaware server IPs
FA_SERVER_IPS=$(piaware-config -show adept-serverhosts | cut -d '{' -f 2 | cut -d '}' -f 1)

# Get flightaware server port
FA_SERVER_PORT=$(piaware-config -show adept-serverport)

# Define function to return number msgs sent to FA from a process for a given time
function check_logs_for_msgs_sent_to_fa () {
    # $1 = sending process as piaware logs it, a PCRE fragment (eg: dump1090, dump978, a UAT port)
    # $2 = number of minutes to consider (piaware logs a summary every 5 minutes)
    # ------
    local intervals=$((($2 + 4) / 5))
    # Look back over the summaries of all feeds, so the window still moves on if this feed's
    # summaries stop matching
    local summaries=$((intervals * FA_SUMMARIES_PER_5MIN))
    # "N msgs recv'd from X (M in last 5m); ..." where M is the count since the previous summary
    local regex_since_last="^\[[^]]+\]\[piaware\]\s+\d+ msgs recv'd from [^(]*$1[^(]*\(\K\d+(?= in last \d+m\);\s+\d+ msgs sent to FlightAware\s*$)"
    # piaware's first summary after it starts has no "(M in last 5m)", only the count so far,
    # which the following summaries don't include
    local regex_first="^\[[^]]+\]\[piaware\]\s+\K\d+(?= msgs recv'd from [^(]*$1[^(]*;\s+\d+ msgs sent to FlightAware\s*$)"
    { grep -P "$FA_SUMMARY_REGEX" /var/log/piaware/current 2>/dev/null || true; } | tail -n "$summaries" |
        { grep -oP "$regex_since_last|$regex_first" || true; } | awk '{ total += $1 } END { print total + 0 }'
}

# Docker's start period (HEALTHCHECK --start-period in the Dockerfile): failures
# don't count until it is over or a check has passed
START_PERIOD_MINUTES=120
# Minutes since the container started, from the start time of PID 1, as the wall
# clock can jump at boot on hosts without an RTC
CONTAINER_UPTIME_MINUTES=$(awk -v hz="$(getconf CLK_TCK)" 'NR == FNR { up = $1; next } { sub(/.*\) /, ""); print int((up - $20 / hz) / 60) }' /proc/uptime /proc/1/stat 2>/dev/null || true)

# Define function to check whether a container could have gone without msgs for
# the whole no-message window. Its log is lost when it restarts (/var/log is a
# tmpfs), so after the start period it gets the rest of the window to see some.
# Not used during the start period, so that "healthy" still means data is flowing.
function too_early_for_no_msgs () {
    # $1 = no-message window in minutes
    # ------
    [[ "$CONTAINER_UPTIME_MINUTES" =~ ^[0-9]+$ ]] &&
        ((CONTAINER_UPTIME_MINUTES >= START_PERIOD_MINUTES && CONTAINER_UPTIME_MINUTES < $1))
}

# Define function to check that msgs from a process were sent to FA within the no-message window
function check_msgs_sent_to_fa () {
    # $1 = name to report (eg: dump1090, dump978)
    # $2 = sending process as piaware logs it, see check_logs_for_msgs_sent_to_fa
    # $3 = no-message window in minutes
    # ------
    local msgs_sent
    msgs_sent=$(check_logs_for_msgs_sent_to_fa "$2" "$3")
    if [[ "$msgs_sent" -gt 0 ]]; then
        echo "$msgs_sent $1 messages sent in past $3 minutes, OK."
    elif too_early_for_no_msgs "$3"; then
        echo "0 $1 messages sent since the container started $CONTAINER_UPTIME_MINUTES minutes ago, OK until it has been up for $3 minutes."
    else
        echo "$msgs_sent $1 messages sent in past $3 minutes, NOT OK."
        EXITCODE=1
    fi
}

# Make sure there is an established connection to flightaware
CONNECTED_TO_FA=""
for FA_SERVER_IP in $FA_SERVER_IPS; do
    SS_LINES=$(ss -Hnt state established dport "$FA_SERVER_PORT" dst "$FA_SERVER_IP" | wc -l)
    if [ "$SS_LINES" -ge 1 ]; then
        CONNECTED_TO_FA="true"
        break 2
    fi
done
# if previous section didn't find a connection to FA, lets try something else
if [[ -z "$CONNECTED_TO_FA" ]]; then
    SS_LINES=$(ss -Hnt state established dport "$FA_SERVER_PORT" | wc -l)
    if [ "$SS_LINES" -ge 1 ]; then
        CONNECTED_TO_FA="true"
    fi
fi
if [[ -z "$CONNECTED_TO_FA" ]]; then
    echo "No connection to Flightaware, NOT OK."
    EXITCODE=1
else
    echo "Connected to Flightaware, OK."
fi

# Make sure 1090MHz data is being sent to flightaware
if [[ -n "$BEASTHOST" || "$RECEIVER_TYPE" == "rtlsdr" ]]; then
    # look for log messages from dump1090
    # With BEASTHOST, piaware describes the feed as "the ADS-B data program at host/port" until it
    # sees a local program listening on port 30005 (dump1090 in relay mode), which with
    # PIAWARE_MINIMAL (receiver-type "other", see 01-piaware) it never does.
    # Match the whole host/port: a UAT_RECEIVER_HOST feed is described the same way.
    FA_1090_SOURCE="dump1090"
    if [[ -n "$BEASTHOST" ]]; then
        FA_1090_SOURCE="(?:dump1090|ADS-B data program at \\Q${BEASTHOST}/${BEASTPORT:-30005}\\E(?![0-9]))"
    fi
    check_msgs_sent_to_fa dump1090 "$FA_1090_SOURCE" "$NO_MSG_TIMEOUT_1090"
fi

# Make sure 978MHz data is being sent to flightaware
if [[ -n "$UAT_RECEIVER_HOST" ]]; then
    # look for log messages from UAT_RECEIVER_HOST/UAT_RECEIVER_PORT
    check_msgs_sent_to_fa dump978 "ADS-B data program at \\Q${UAT_RECEIVER_HOST}/${UAT_RECEIVER_PORT:-30978}\\E(?![0-9])" "$NO_MSG_TIMEOUT_978"
elif [[ "$UAT_RECEIVER_TYPE" == "rtlsdr" ]]; then
    # look for log messages from dump978 (dump978-fa once piaware has identified the process)
    check_msgs_sent_to_fa dump978 dump978 "$NO_MSG_TIMEOUT_978"
fi

# Make sure web server listening on port 80
if [ "$(ss -Hltn sport 80 | wc -l)" -ge 1 ]; then
    echo "Webserver listening on port 80, OK."
else
    echo "Webserver not listening on port 80, NOT OK."
    EXITCODE=1
fi

# Make sure web server listening on port 8080
if [ "$(ss -Hltn sport 8080 | wc -l)" -ge 1 ]; then
    echo "Webserver listening on port 8080, OK."
else
    echo "Webserver not listening on port 8080, NOT OK."
    EXITCODE=1
fi

# Exit with determined exit status
exit "$EXITCODE"
