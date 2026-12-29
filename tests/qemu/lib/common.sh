#!/usr/bin/env bash
# Shared helpers for the QEMU functional suites. Runs inside the guest as root.
# Every mode must FAIL when a required fixture is missing; nothing here may
# convert a missing prerequisite into a skip.
set -Eeuo pipefail

OVSCI_ROOT=${OVSCI_ROOT:-/opt/ovsci}
OVSCI_BIN="$OVSCI_ROOT/bin"
OVSCI_TESTDATA="/opt/ovsci-tests/testdata"
OVSCI_RESULTS=${OVSCI_RESULTS:-/var/tmp/ovsci-results}
OVSCI_LOGS="$OVSCI_RESULTS/logs"
OVSCI_CNI_PATH=/opt/cni/bin
OVSCI_OVS_BIN="$OVSCI_ROOT/bin/ovs.real"
OVSCI_ECHO="$OVSCI_TESTDATA/packet-echo.py"
OVSCI_FACTS=${OVSCI_FACTS:-/opt/ovsci/device-facts.json}
MOCK_DEBUG_ROOT=/sys/kernel/debug/mock_smartnic

mkdir -p "$OVSCI_RESULTS" "$OVSCI_LOGS"

# ---------------------------------------------------------------- results ----
declare -a CASES=()
declare -a FAILURES=()
declare -i TOTAL=0 PASSED=0 FAILED=0
_CURRENT=""

xml_escape() {
  local s=$1
  s=${s//&/&amp;}
  s=${s//</&lt;}
  s=${s//\]\]>/]]&gt;}
  printf '%s' "$s"
}

junit_write() {
  local suite=$1 out="$OVSCI_RESULTS/junit-$suite.xml" ts
  ts=$(date -u +%Y-%m-%dT%H:%M:%S)
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<testsuites name="qemu-%s" tests="%d" failures="%d" time="0">\n' \
      "$suite" "$TOTAL" "$FAILED"
    printf '<testsuite name="%s" tests="%d" failures="%d" timestamp="%s">\n' \
      "$suite" "$TOTAL" "$FAILED" "$ts"
    local entry name status detail msg
    for entry in "${CASES[@]}"; do
      name=$(xml_escape "${entry%%|*}")
      status=$(cut -d'|' -f2 <<<"$entry")
      detail=${entry#*|}; detail=${detail#*|}
      msg=$(xml_escape "$detail")
      printf '<testcase name="%s" classname="qemu.%s"' "$name" "$suite"
      if [[ $status != pass ]]; then
        printf '><failure message="%s"><![CDATA[%s]]></failure></testcase>\n' \
          "$msg" "$msg"
      else
        printf '/>\n'
      fi
    done
    printf '</testsuite>\n</testsuites>\n'
  } > "$out"
}

case_start() {
  _CURRENT=$1
  echo "### CASE: $_CURRENT"
}

case_result() {
  local status=$1 detail=${2:-}
  TOTAL+=1
  CASES+=("$_CURRENT|$status|$detail")
  if [[ $status == pass ]]; then
    PASSED+=1
    echo "### PASS: $_CURRENT"
  else
    FAILED+=1
    FAILURES+=("$_CURRENT: $detail")
    echo "### FAIL: $_CURRENT: $detail"
  fi
}

assert_eq() {
  local desc=$1 expected=$2 actual=$3
  if [[ $expected == "$actual" ]]; then
    return 0
  fi
  case_result fail "$desc: expected '$expected', got '$actual'"
  return 1
}

assert_contains() {
  local desc=$1 needle=$2 file=$3
  if grep -qF -- "$needle" "$file"; then
    return 0
  fi
  case_result fail "$desc: '$needle' not found in $(basename "$file")"
  return 1
}

assert_cmd() {
  local desc=$1; shift
  if "$@" > "$OVSCI_LOGS/cmd-$$_$RANDOM.log" 2>&1; then
    return 0
  fi
  case_result fail "$desc: command failed: $*"
  return 1
}

finish_suite() {
  local suite=$1 rc=0
  junit_write "$suite"
  {
    printf '{"suite":"%s","total":%d,"passed":%d,"failed":%d,"cases":[\n' \
      "$suite" "$TOTAL" "$PASSED" "$FAILED"
    local first=true entry name status detail
    for entry in "${CASES[@]}"; do
      name=${entry%%|*}; status=$(cut -d'|' -f2 <<<"$entry"); detail=${entry#*|}; detail=${detail#*|}
      $first || printf ','
      first=false
      jq -cn --arg n "$name" --arg s "$status" --arg d "$detail" \
        '{name:$n,status:$s,detail:$d}'
    done
    printf '\n]}\n'
  } > "$OVSCI_RESULTS/results-$suite.json"
  echo "### SUITE $suite: $PASSED/$TOTAL passed, $FAILED failed"
  ((FAILED == 0)) || rc=1
  return "$rc"
}

on_suite_exit() {
  local rc=$?
  [[ -n ${SUITE:-} ]] && finish_suite "$SUITE" || true
  exit "$rc"
}
trap on_suite_exit EXIT

# ----------------------------------------------------------------- CNI io ----

# cni_call <command> <containerid> <netns> <ifname> <stdin-file> [cni-args]
# Stdout/err land in $OVSCI_LOGS/cni-<id>-<command>.{out,err}; sets CNI_RC.
# Set OVSCI_CALL_BIN to drive a different fixture binary (mirror plugins).
cni_call() {
  local command=$1 id=$2 netns=$3 ifname=$4 stdin=$5 args=${6:-}
  local out="$OVSCI_LOGS/cni-$id-$command.out" err="$OVSCI_LOGS/cni-$id-$command.err"
  local bin=${OVSCI_CALL_BIN:-$OVSCI_OVS_BIN} rc=0
  CNI_COMMAND=$command CNI_CONTAINERID=$id \
    CNI_NETNS=${netns:-} CNI_IFNAME=$ifname \
    CNI_PATH=$OVSCI_CNI_PATH CNI_ARGS=$args \
    "$bin" < "$stdin" > "$out" 2> "$err" || rc=$?
  CNI_RC=$rc
  [[ $CNI_RC -eq 0 ]] || echo "### cni $command rc=$CNI_RC: $(tail -1 "$err")"
  CNI_STDOUT=$out
}

# Merge the captured ADD result into the original config as prevResult for
# CHECK: {"cniVersion":..., "prevResult": <add-result>}
make_check_stdin() {
  local conf=$1 addout=$2 out=$3
  jq -c --slurpfile add "$addout" 'del(.prevResult) + {prevResult: $add[0]}' "$conf" > "$out"
}

# ------------------------------------------------------------------- OVS ----

ovs() { timeout 10 ovs-vsctl --timeout=5 "$@"; }

ovs_port_on_bridge() {
  [[ $(ovs port-to-br "$1" 2>/dev/null) == "$2" ]]
}

# Wait for a port to exist on the bridge, have a valid ofport and no Interface.error.
ovs_wait_port_healthy() {
  local iface=$1 bridge=$2 i ofport err
  for ((i = 0; i < 50; i++)); do
    if ovs_port_on_bridge "$iface" "$bridge"; then
      ofport=$(ovs --if-exists get interface "$iface" ofport 2>/dev/null || true)
      err=$(ovs --if-exists get interface "$iface" error 2>/dev/null || true)
      if [[ $ofport =~ ^[0-9]+$ ]] && [[ $err == '[]' || -z $err ]]; then
        echo "$ofport"
        return 0
      fi
    fi
    sleep 0.5
  done
  echo ""
  return 1
}

ovs_ofport() {
  ovs --if-exists get interface "$1" ofport 2>/dev/null || echo ""
}

ovs_drop_rule() {
  local bridge=$1 dl_udp_port=$2
  timeout 10 ovs-ofctl add-flow "$bridge" "table=0,udp,tp_dst=$dl_udp_port,actions=drop"
}

ovs_del_drop_rule() {
  local bridge=$1 dl_udp_port=$2
  # del-flows with a flow spec is already idempotent; ovs-ofctl has no
  # --if-exists option (that is an ovs-vsctl modifier).
  timeout 10 ovs-ofctl del-flows "$bridge" "udp,tp_dst=$dl_udp_port"
}

# --------------------------------------------------------------- traffic ----

# ovs_port_rx_tx <iface>: "rx_bytes tx_bytes rx_packets tx_packets" snapshot
ovs_port_counters() {
  local iface=$1
  ip -j -s link show dev "$iface" 2>/dev/null | \
    jq -r '.[0].stats64 | "\(.rx.bytes) \(.tx.bytes) \(.rx.packets) \(.tx.packets)"' 2>/dev/null || echo "0 0 0 0"
}

# True when the JSON traffic report at <file> shows zero loss and mismatches.
probe_ok() {
  jq -e '(.loss // -1) == 0 and ((.mismatched // 0) == 0)' "$1" >/dev/null 2>&1
}

iface_counters() {
  local iface=$1 d
  d=/sys/class/net/$iface/statistics
  if [[ -r $d/rx_bytes ]]; then
    echo "$(cat "$d/rx_bytes") $(cat "$d/tx_bytes") $(cat "$d/rx_packets") $(cat "$d/tx_packets")"
  else
    echo "0 0 0 0"
  fi
}

# counters_delta <before> <after>: "rx_bytes tx_bytes rx_packets tx_packets"
counters_delta() {
  read -r a1 a2 a3 a4 <<<"$1"
  read -r b1 b2 b3 b4 <<<"$2"
  echo "$((b1 - a1)) $((b2 - a2)) $((b3 - a3)) $((b4 - a4))"
}

# traffic_exchange <src-ns> <src-if> <src-ip> <dst-ns> <dst-if> <dst-ip> <port> <count>
# Sends nonce UDP payloads to the reflector in <dst-ns> and requires every
# datagram to be echoed back with its original payload.
traffic_exchange() {
  local srcns=$1 srcip=$3 dstns=$4 dstip=$6 port=$7 count=${8:-25}
  ip netns exec "$dstns" python3 "$OVSCI_ECHO" --listen "$port" --port "$port" \
    --report "$OVSCI_LOGS/echo-$port-$(date +%s%N).json" >/dev/null 2>&1 &
  local listener=$!
  sleep 1
  ip netns exec "$srcns" python3 "$OVSCI_ECHO" \
    --target "$dstip" --port "$port" --count "$count" \
    --report "$OVSCI_LOGS/echo-out-$port-$(date +%s%N).json" > "$OVSCI_LOGS/tx-$port.log" 2>&1
  local rc=$?
  kill "$listener" 2>/dev/null || true
  wait "$listener" 2>/dev/null || true
  # The driver reports both directions; require zero loss.
  return "$rc"
}

# ------------------------------------------------------------ netns utils ----

netns_add() {
  ip netns add "$1"
}

netns_del() {
  ip netns del "$1" 2>/dev/null || true
}

netns_set_addr() {
  local ns=$1 dev=$2 ipaddr=$3
  ip -n "$ns" addr add "$ipaddr" dev "$dev"
  ip -n "$ns" link set "$dev" up
  ip -n "$ns" link set lo up
}

# mock debug counters: mock_stat <pf-bdf> <stat>
mock_stat() {
  cat "$MOCK_DEBUG_ROOT/$1/stats" 2>/dev/null | jq -r ".$2 // 0"
}

tc_filter_packets() {
  local dev=$1 out
  out=$(tc -j -s filter show dev "$dev" ingress 2>/dev/null | \
    jq '[.. | objects | select(has("packets")) | .packets] | add // 0' 2>/dev/null) || true
  echo "${out:-0}"
}

# vf_mac <uplink> <vf-index>: the PF netlink VF MAC, via iproute2 JSON.
vf_mac() {
  ip -j -d link show dev "$1" 2>/dev/null | \
    jq -r --argjson vf "$2" '.[0].vfinfo_list[]? | select(.vf == $vf) | .address' 2>/dev/null
}
