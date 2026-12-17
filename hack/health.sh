#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Pair health gate (#18): one 4 GiB write-only NIXL probe, proxy DRAM -> client VRAM. Fails unless
# it reaches MIN_GBPS and the proxy's EFA write-error counter did not move. A degraded pair once
# produced a full ladder of plausible-looking rows at 13.6 Gb/s; this stops that before it starts.
# With ALL_RAILS=1 it also fails unless every EFA device on the proxy carried writes (G2,
# multi-card proxies). It also fails when the probe saw any EFA retransmit or retransmit timeout on
# the proxy (#114): both degraded pairs in G2 showed them during this probe (5/1 and 2/1, one of them
# passing the rate floor at 194 Gb/s and then running at ~23 Gb/s under load), and no healthy pair
# did (0/0 in all 9 probes). ALLOW_RETRANS=1 reports them without failing.
#
#   ADIT_SPAWN=... [ALL_RAILS=1] [ALLOW_RETRANS=1] bash hack/health.sh <client-box> <proxy-box> <client-ip> [min_gbps=180]
set +e
set -uo pipefail
echo "opts=$-"
CLIENT=$1 PROXY=$2 CIP=$3 MIN=${4-180}
probe() { bash "$(dirname "$0")/wseries.sh" "$CLIENT" "$PROXY" "$CIP" 1 0 4096 32 health | grep '^health,' | tail -1; }
line=$(probe)
echo "health: $line"
# The first probe of a fresh pair can show a few retransmits that do not recur: a validation pair
# showed 24/2 at 274 Gb/s, then 0/0 at 299-311 Gb/s twice (2026-12-17). When retransmits are the
# only fault, re-probe once and judge the second probe; a degraded pair keeps them (both G2 cases).
r=$(cut -d, -f10 <<<"$line"); t=$(cut -d, -f11 <<<"$line"); g=$(cut -d, -f7 <<<"$line")
if [[ ${ALLOW_RETRANS-0} != 1 && ( ${r:-0} != 0 || ${t:-0} != 0 ) ]] && awk -v g="${g:-0}" -v m="$MIN" 'BEGIN{exit !(g>=m)}'; then
    echo "health: retransmits ${r}/${t} on the first probe; re-probing once"
    line=$(probe)
    echo "health: $line"
fi
gbps=$(cut -d, -f7 <<<"$line")
werr=$(cut -d, -f9 <<<"$line")
retr=$(cut -d, -f10 <<<"$line")
rto=$(cut -d, -f11 <<<"$line")
verdict=$(cut -d, -f12 <<<"$line")
rails=$(cut -d, -f13 <<<"$line")
if [[ ${ALL_RAILS-0} == 1 && ( -z $rails || ${rails%/*} != "${rails#*/}" ) ]]; then
    echo "HEALTH FAIL: rails=${rails:-none}: not every proxy EFA device carried writes"
    exit 1
fi
if [[ -z $gbps || $verdict != PASS || ${werr:-1} != 0 ]] || ! awk -v g="$gbps" -v m="$MIN" 'BEGIN{exit !(g>=m)}'; then
    echo "HEALTH FAIL: gbps=${gbps:-none} (min $MIN) wr_err_delta=${werr:-?} verdict=${verdict:-none}"
    exit 1
fi
if [[ ${ALLOW_RETRANS-0} != 1 && ( ${retr:-1} != 0 || ${rto:-1} != 0 ) ]]; then
    echo "HEALTH FAIL: gbps=$gbps retrans_pkts_delta=${retr:-?} retrans_timeouts_delta=${rto:-?}: a healthy pair shows 0/0 (#114)"
    exit 1
fi
echo "HEALTH OK: gbps=$gbps rails=${rails:-?} retrans=${retr:-?}/${rto:-?}"
