#!/bin/bash
# flowfix - Sycope gets no flows from this probe: find out why and fix the nprobe side.
#   bash flowfix.sh check   READ-ONLY: nprobe running? licence, template intact, PF_RING ring counting,
#                           packets leaving to the collector, disk, reboot, factory nprobe.service
#   bash flowfix.sh fix     start/restart nprobe with the profile when it is missing, broken, not exporting or runs
#                           other arguments (FORCE=1: always restart), then check again
#   bash flowfix.sh run     nprobe from the profile in the foreground for 20 s: shows why it does not start
#   bash flowfix.sh logs    READ-ONLY: error lines of every relevant log, grouped (LOGSINCE="-24h" default,
#                           e.g. LOGSINCE="2026-12-09 13:00")
#   bash flowfix.sh unit    install nprobe-sycope.service from the profile so nprobe survives a reboot
#   bash flowfix.sh minimal TEST: same collector/interface, only the core Sycope template (recorder installer),
#                           to see whether Sycope rejects a field of nprobe 11.2; back: bash flowfix.sh fix
# Profile = nprobe-sycope.args in this repo (one argument per line), recorded from the process that ran
# 2026-09-23..2026-12-09; PROFILE=host uses /root/ntopup/nprobe.cmdline from the host instead.
#   bash flowfix.sh both       = IFACES=<n2disk NICs> FORCE=1 fix   (nprobe on every NIC n2disk records)
#   bash flowfix.sh both-unit  = the same as a systemd unit (survives a reboot)
# IFACES=eno1np0,eno2np1 overrides the capture interface(s) of the profile (one nprobe, one PF_RING ring on
# both NICs, like n2disk). Do it after flows are back with the plain profile, then FORCE=1 ... fix, then unit.
# Ubuntu 24.04: everything is in the journal (no /var/log/syslog).
# Never touches n2disk or the licence files.
set -u
case ${1:-} in both|both-unit) IFACES=$(sed -nE 's/^\s*(-i|--interface)[= ]+//p' /etc/n2disk/n2disk.conf 2>/dev/null | head -1); FORCE=1
  [ -n "$IFACES" ] || { echo "STOP: no -i in /etc/n2disk/n2disk.conf"; exit 1; }; MODE=${1%-unit}; [ "$1" = both-unit ] && MODE=unit ;; *) MODE=${1:-check} ;; esac
[ "$MODE" = both ] && MODE=fix
HERE=$(cd "$(dirname "$0")" && pwd); HOSTF=/root/ntopup/nprobe.cmdline; ST=/root/flowfix; mkdir -p $ST
if [ "${PROFILE:-repo}" = host ]; then SRC=$(tr '\0' '\n' < $HOSTF 2>/dev/null); else SRC=$(cat $HERE/nprobe-sycope.args 2>/dev/null); fi
CMDF=$ST/profile.cmdline
printf '%s\n' "$SRC" | awk -v ifs="${IFACES:-}" 'p&&ifs!=""{print ifs; p=0; next} {p=($0=="-i"); print}' | tr '\n' '\0' > $CMDF
CORE="%IPV4_SRC_ADDR %IPV4_DST_ADDR %IPV6_SRC_ADDR %IPV6_DST_ADDR %INPUT_SNMP %OUTPUT_SNMP %IN_PKTS %IN_BYTES %FIRST_SWITCHED %LAST_SWITCHED %L4_SRC_PORT %L4_DST_PORT %TCP_FLAGS %PROTOCOL %SRC_TOS %SRC_VLAN %L7_PROTO"
LOG=$ST/flowfix-$(date +%Y%m%d-%H%M%S).log; exec > >(tee -a $LOG) 2>&1
UNIT=nprobe-sycope.service
FAILS=0
hdr()  { echo; echo "=== $*"; }
ok()   { echo "  ok    $*"; }
SUM=$(mktemp)
bad()  { echo "  FAIL  $*"; FAILS=$((FAILS+1)); echo "FAIL  $*" >> $SUM; }
warn() { echo "  WARN  $*"; echo "WARN  $*" >> $SUM; }
summary() { echo; echo "===== SUMMARY (photo this) ====="; echo "  $(hostname) $(date '+%F %T')  nprobe: $(pgrep -x nprobe | tr '\n' ' ')  if: $IFACE"
  sort -u $SUM | cut -c1-150 | sed 's/^/  /'; [ -s $SUM ] || echo "  no FAIL / WARN"; echo "  full log: $LOG"; }
die()  { echo; echo "STOP: $*"; echo "log: $LOG"; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
[ -n "$SRC" ] || die "no profile: git pull (nprobe-sycope.args), or PROFILE=host needs $HOSTF"
arg()  { tr '\0' '\n' < "$CMDF" | awk -v o="$1" 'f{print; exit} $0==o{f=1}'; }   # value after option $1
COLL=$(arg -n); IFACE=$(arg -i); CHOST=${COLL%:*}; CPORT=${COLL##*:}
N2IF=$(sed -nE 's/^\s*(-i|--interface)[= ]+//p' /etc/n2disk/n2disk.conf 2>/dev/null | head -1)
ALLIF=$(echo "$IFACE,$N2IF" | tr ',' '\n' | grep . | sort -u | tr '\n' ' ')
pids() { { pgrep -x nprobe; pgrep -f "(^|/)nprobe( |$)"; systemctl show -p MainPID --value $UNIT 2>/dev/null | grep -v "^0$"; } | sort -un | while read -r p; do [ -d /proc/$p ] && [ "$p" != $$ ] && grep -qa nprobe /proc/$p/cmdline && echo $p; done; }
ring() { local p; for p in $(pids); do ls /proc/net/pf_ring/ 2>/dev/null | grep -E "^$p-" ; done; }
ringpk() { awk -F': *' '/^Tot Packets/{print $2}' /proc/net/pf_ring/$1 2>/dev/null; }
tplargs() { tr '\0' '\n' < /proc/$1/cmdline | grep -c '%'; }
sent() { timeout ${1:-40} tcpdump -ni any -c 20 "udp and dst host $CHOST and dst port $CPORT" 2>/dev/null | wc -l; }

ERRRE='error|fail|fatal|invalid|expired|unknown|denied|refused|unable|cannot|can.t |segfault|oom|out of memory|killed|link is down|link down|no such|timeout|timed out|overflow|lost|drop|exception|abort|panic'
NOISE='drop stats: *\[0 bytes|\[0 flows/0\.00 %\]|Tot Pkt Lost *: *0|errors: 0|0 drop|dropped 0|ExecStopPost|reset-failed'
grp() {   # stdin journal/log lines -> "count  first .. last  message", newest groups last, max $1 groups
  grep -iE "$ERRRE" | grep -viE "$NOISE" | awk -v max=${1:-12} '
    { t=$1" "$2" "$3; m=$0; sub(/^[A-Z][a-z][a-z] +[0-9]+ [0-9:]+ [^ ]+ /,"",m); k=m
      gsub(/\[[0-9]+\]/,"[]",k); gsub(/[0-9][0-9]\/[A-Za-z]{3}\/[0-9]{4} [0-9:]{8} /,"",k); gsub(/0x[0-9a-f]+|[0-9]{3,}/,"N",k)
      if(!(k in n)){o[++c]=k; f[k]=t; s[k]=m}; n[k]++; l[k]=t }
    END{ st=(c>max?c-max+1:1); if(c>max) printf "    (%d older kinds of lines not shown)\n", c-max
         for(i=st;i<=c;i++){k=o[i]; printf "    %5dx  %s .. %s  %s\n", n[k], f[k], l[k], substr(s[k],1,170)} }'; }
logs() {
  local since=${LOGSINCE:--24h} u x
  hdr "logs since $since: error lines (count, first .. last, message)"
  for u in nprobe-sycope.service nprobe.service n2disk.service pf_ring.service cluster.service ntop-license-manager.service; do
    systemctl cat $u >/dev/null 2>&1 || continue
    x=$(journalctl -u $u --since "$since" --no-pager -o short 2>/dev/null | grp 10)
    [ -n "$x" ] && { echo "  -- $u"; echo "$x"; } || echo "  -- $u: no error lines"; done
  x=$(journalctl -t nprobe --since "$since" --no-pager -o short 2>/dev/null | grp 15)   # manual nprobe (-G logs to the journal as nprobe)
  [ -n "$x" ] && { echo "  -- nprobe (manual process, journal tag nprobe)"; echo "$x"; } || echo "  -- nprobe (journal tag nprobe): no error lines"
  x=$(journalctl -k --since "$since" --no-pager -o short 2>/dev/null | grep -iE 'pf_ring|i40e|ice|eno[0-9]|link|oom|segfault|nprobe|n2disk|dkms|hung|nvme|blk|ext4|xfs|I/O error' | grp 15)
  [ -n "$x" ] && { echo "  -- kernel"; echo "$x"; } || echo "  -- kernel: no relevant error lines"
  x=$(journalctl --since "$since" --no-pager -o short 2>/dev/null | grep -E 'systemd\[1\]' | grep -iE 'nprobe|n2disk|pf_ring|cluster' | grp 10)
  [ -n "$x" ] && { echo "  -- systemd about nprobe/n2disk/pf_ring"; echo "$x"; }
  for f in /var/log/ntop-systemd.log /var/log/nprobe/*.log /var/log/n2disk/*.log /var/log/dpkg.log /root/ntopup/dpkg-*.log; do
    [ -f "$f" ] || continue; x=$(tail -n 3000 "$f" | grp 6)
    [ -n "$x" ] && { echo "  -- $f (last 3000 lines)"; echo "$x"; }; done
  if [ -n "$(pids)" ]; then x=$(for r in $(ring); do awk -F': *' '/^Tot Pkt Lost/{print "    ring '"$r"' lost so far: " $2}' /proc/net/pf_ring/$r; done); [ -n "$x" ] && { echo "  -- PF_RING"; echo "$x"; }; fi
  for i in $ALLIF; do [ -d /sys/class/net/$i ] && echo "  -- $i: link $(cat /sys/class/net/$i/operstate), rx_missed_errors $(cat /sys/class/net/$i/statistics/rx_missed_errors 2>/dev/null) (cumulative, wraps at 2^32)"; done; }

check() {
  : > $SUM
  FAILS=0
  hdr "host"; echo "  $(hostname)  $(date '+%F %T %Z')  up $(uptime -p)  (boot $(uptime -s))"
  echo "  collector from saved argv: $COLL   capture interface: $IFACE"
  df -P / /storage/pcaps 2>/dev/null | awk 'NR>1{u=$5+0; printf "  disk %-22s %s used\n", $6, $5; if(u>=98) f=1} END{exit f}' || bad "a filesystem is full"

  hdr "profile"
  echo "  using $([ "${PROFILE:-repo}" = host ] && echo "host copy $HOSTF" || echo "repo nprobe-sycope.args")${IFACES:+, interfaces overridden: $IFACES}"
  echo "  nprobe captures: $IFACE    n2disk records: ${N2IF:-?}"
  for i in $(echo "$N2IF" | tr ',' ' '); do echo ",$IFACE," | grep -q ",$i," || warn "$i is recorded by n2disk but nprobe does not read it: no flows from it in Sycope (IFACES=$N2IF FORCE=1 bash flowfix.sh fix)"; done
  if [ -s $HOSTF ] && [ "${PROFILE:-repo}" != host ]; then cmp -s <(tr '\n' '\0' < $HERE/nprobe-sycope.args) $HOSTF && ok "host copy $HOSTF is identical to the repo profile" ||
    { [ -n "${IFACES:-}" ] && echo "  (host copy compared before the IFACES override)"; warn "host copy $HOSTF differs from the repo profile:"; diff <(tr '\0' '\n' < $HOSTF) $HERE/nprobe-sycope.args | head -8 | sed 's/^/      /'; }; fi
  hdr "nprobe processes"
  P=$(pids)
  if [ -z "$P" ]; then bad "no nprobe running: no flows go to Sycope (after a reboot it does not start by itself unless '$UNIT' is installed)"
  else for p in $P; do
      u=$(ps -o unit= -p $p 2>/dev/null | tr -d ' '); c=$(tr '\0' ' ' < /proc/$p/cmdline | cut -c1-110)
      echo "  pid $p  started $(ps -o lstart= -p $p)  unit ${u:-none}"; echo "    $c"
      if tr '\0' '\n' < /proc/$p/cmdline | grep -qx -- "$COLL"; then
        n=$(tplargs $p); [ "$n" = 1 ] && ok "pid $p: exports to $COLL, template is one argument" ||
          bad "pid $p: template split into $n arguments (typed by hand): Sycope gets almost empty flows"
        ri=$(tr '\0' '\n' < /proc/$p/cmdline | awk 'p{print;exit} {p=($0=="-i")}')
        if cmp -s <(tr '\0' '\n' < /proc/$p/cmdline | awk 'p{print "IF";p=0;next} {p=($0=="-i");print}') <(tr '\0' '\n' < $CMDF | awk 'p{print "IF";p=0;next} {p=($0=="-i");print}')
        then ok "pid $p runs the profile (interfaces: $ri)"; else warn "pid $p argv differs from the profile (not only -i)"; fi
        journalctl --since "$(date -d "$(ps -o lstart= -p $p)" "+%F %T")" --no-pager 2>/dev/null | grep -E "nprobe\[[0-9]+\]" | grep -iE "warning|unknown|invalid|error|bytes long|template" | head -8 | sed 's/^/      /'
      else warn "pid $p does not export to $COLL (factory nprobe.service or another instance)"; fi
    done; fi
  [ "$(echo $P | wc -w)" -gt 1 ] && warn "more than one nprobe: the licence may allow only one instance"
  systemctl is-active --quiet nprobe.service 2>/dev/null && bad "factory nprobe.service is running (/run/nprobe.conf, not the Sycope one): stop + disable it"
  systemctl cat $UNIT >/dev/null 2>&1 && echo "  $UNIT: $(systemctl is-enabled $UNIT 2>/dev/null) / $(systemctl is-active $UNIT)"

  hdr "licence"
  sh -c 'timeout 20 nprobe --version 2>&1' | grep -E '^(Version|SystemID|License|Edition)' | sed 's/^/  /'
  sh -c 'timeout 20 nprobe --version 2>&1' | grep -E '^License:' | grep -qiE 'invalid|expired' && bad "nprobe licence invalid or expired"

  hdr "PF_RING"
  echo "  $(sed -n 's/^PF_RING Version *: */pf_ring /p' /proc/net/pf_ring/info 2>/dev/null)"
  R=$(ring)
  if [ -z "$R" ] && [ -n "$P" ]; then bad "nprobe has no PF_RING ring: it captures nothing"
  else for r in $R; do a=$(ringpk $r); sleep 3; b=$(ringpk $r)
      [ "${b:-0}" -gt "${a:-0}" ] && ok "ring $r receives $(( (b-a)/3 )) pkt/s" || bad "ring $r receives no packets (link / mirror on $IFACE?)"; done; fi
  for i in $ALLIF; do [ -d /sys/class/net/$i ] || { bad "interface $i does not exist"; continue; }
    a=$(cat /sys/class/net/$i/statistics/rx_packets); sleep 2; b=$(cat /sys/class/net/$i/statistics/rx_packets)
    echo "  $i: $(cat /sys/class/net/$i/operstate), $(( (b-a)/2 )) pkt/s at the driver"; done

  hdr "export to $COLL"
  echo "  route: $(ip route get $CHOST 2>/dev/null | head -1)"
  if have_tcpdump; then age=$(npage); w=40; [ "$age" -lt 150 ] && w=$((150-age)); [ $w -lt 40 ] && w=40
    [ "$age" -lt 150 ] && echo "  nprobe started ${age}s ago: watching ${w}s (the first flows leave ~1-2 min after a start)" || echo "  watching up to ${w}s"
    n=$(sent $w)
    if [ "$n" -gt 0 ]; then ok "$n flow packets left for $COLL"
    elif [ -z "$P" ]; then bad "no flow packets leave for $COLL (no nprobe)"
    else bad "no flow packets leave for $COLL in ${w}s although nprobe runs for $(npage)s"; fi
  else warn "tcpdump missing: cannot see the export"; fi
  journalctl --since "-15min" --no-pager 2>/dev/null | grep -E 'nprobe\[' | grep -E 'Flow export stats|drop stats' | tail -2 | sed 's/^/  /'

  logs
  echo; if [ $FAILS = 0 ]; then
    echo "PROBE SIDE OK: flows leave for $COLL. If Sycope still shows nothing, look at Sycope:"
    echo "  - flow sources / devices: last seen of this probe, a NEW unassigned source (nprobe 11.2 since 2026-12-09"
    echo "    sends a new Source ID / template), template or parse errors in the collector"
    echo "  - do the other flow sources stop too? then it is Sycope itself (disk, services), not the probe"
  else echo "PROBE SIDE: $FAILS problem(s). Fix: bash flowfix.sh fix"; fi; }
npage() { local m=999999 p a; for p in $(pids); do a=$(ps -o etimes= -p $p 2>/dev/null | tr -d ' '); [ -n "$a" ] && [ "$a" -lt "$m" ] && m=$a; done; echo $m; }
have_tcpdump() { command -v tcpdump >/dev/null 2>&1; }

stopnp() {   # stop every nprobe and wait until it is really gone (licence: one instance)
  local i; systemctl stop $UNIT 2>/dev/null; pkill -x nprobe 2>/dev/null; pkill -f "(^|/)nprobe( |$)" 2>/dev/null
  for i in $(seq 1 20); do [ -z "$(pids)" ] && return 0; sleep 1; done
  pkill -9 -x nprobe 2>/dev/null; sleep 2; [ -z "$(pids)" ] || echo "  WARN  nprobe still running: $(pids)"; }
start_nprobe() {
  local t0; t0=$(date '+%F %T')
  if systemctl cat $UNIT >/dev/null 2>&1 && systemctl is-enabled --quiet $UNIT; then systemctl restart $UNIT
  else ( cd /root && xargs -0 -a "$CMDF" env > $ST/start.out 2>&1 ); fi
  sleep 8
  if [ -z "$(pids)" ]; then
    bad "nprobe exited right after the start. Its last words:"
    { cat $ST/start.out 2>/dev/null; journalctl --since "$t0" --no-pager -o cat 2>/dev/null | grep -iE 'nprobe'; } |
      grep -iE 'error|fail|invalid|unable|cannot|denied|licen|no such|unknown|exit|abort' | tail -12 | cut -c1-160 | sed 's/^/      /'
    echo "  more: bash flowfix.sh run   (nprobe in the foreground for 20 s)"
  fi; }

case $MODE in
check) check ;;
logs)  logs ;;
fix)
  hdr "fix"
  systemctl is-active --quiet nprobe.service 2>/dev/null && { systemctl stop nprobe.service; systemctl disable nprobe.service 2>/dev/null; echo "  stopped + disabled factory nprobe.service"; }
  need=0; P=$(pids)
  [ -z "$P" ] && need=1
  for p in $P; do tr '\0' '\n' < /proc/$p/cmdline | grep -qx -- "$COLL" || continue
    [ "$(tplargs $p)" = 1 ] || need=1
    cmp -s /proc/$p/cmdline $CMDF || { systemctl is-active --quiet $UNIT || need=1; }; done
  [ "${FORCE:-0}" = 1 ] && need=1
  [ -n "$P" ] && [ -z "$(ring)" ] && need=1
  if [ $need = 0 ] && have_tcpdump && [ "$(npage)" -ge 150 ] && [ "$(sent 40)" = 0 ]; then need=1; fi
  if [ $need = 1 ]; then
    [ -n "$P" ] && { echo "  stopping nprobe: $P"; systemctl stop $UNIT 2>/dev/null; stopnp; }
    echo "  starting nprobe with the profile ($CMDF)"; start_nprobe
  else echo "  nprobe looks fine, nothing restarted"; fi
  check ;;
run)
  hdr "nprobe in the foreground for 20 s (profile without -G), output -> $ST/run.out"
  [ -n "$(pids)" ] && stopnp
  ( cd /root && tr '\0' '\n' < "$CMDF" | grep -vx -- '-G' | tr '\n' '\0' | timeout 20 xargs -0 env > $ST/run.out 2>&1 ); echo "  exit code $?  (124 = still running after 20 s = it starts fine)"
  grep -iE 'error|fail|invalid|unable|cannot|denied|licen|no such|unknown|warning|exporting|capturing|bytes long' $ST/run.out | head -20 | cut -c1-160 | sed 's/^/  /'
  echo "  last lines:"; tail -5 $ST/run.out | cut -c1-160 | sed 's/^/  /'
  echo "  nprobe is NOT left running. Start it: bash flowfix.sh fix" ;;
minimal)
  hdr "TEST with the core Sycope template (not the customer profile)"
  P=$(pids); [ -n "$P" ] && { systemctl stop $UNIT 2>/dev/null; stopnp; }
  ( cd /root && nprobe -n "$COLL" -i "$IFACE" -t 60 -d 15 -u 1 -Q 2 -V 10 -T "$CORE" -G >/dev/null 2>&1 ); sleep 8
  echo "  started: $(pgrep -a -x nprobe | cut -c1-100)"
  echo "  interfaces: $IFACE"
  echo "  if Sycope shows flows now and not with the full profile, a field of the profile is the problem on nprobe 11.2"
  echo "  back to the customer profile: bash flowfix.sh fix"
  check ;;
unit)
  # systemd: -G (daemon) off, every % doubled (systemd specifiers), each argument quoted
  EXEC=$(tr '\0' '\n' < "$CMDF" | grep -vx -- '-G' | sed 's/%/%%/g; s/"/\\"/g; s/.*/"&"/' | tr '\n' ' ')
  BIN=$(command -v nprobe); EXEC="$BIN ${EXEC#\"nprobe\" }"
  cat > /etc/systemd/system/$UNIT <<EOF
[Unit]
Description=nprobe for Sycope (argv saved from the manual process, see /root/ntopup/nprobe.cmdline)
After=network-online.target pf_ring.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=$EXEC
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  echo "  wrote /etc/systemd/system/$UNIT"; systemctl cat $UNIT | grep ExecStart | cut -c1-160
  P=$(pids); [ -n "$P" ] && { echo "  stopping manual nprobe: $P"; stopnp; }
  systemctl enable --now $UNIT; sleep 8
  systemctl is-active --quiet $UNIT && ok "$UNIT active and enabled (starts at boot)" || {
    journalctl -u $UNIT -n 20 --no-pager | sed 's/^/  /'; bad "$UNIT did not start; back to the manual way:"
    systemctl disable --now $UNIT; ( cd /root && xargs -0 -a "$CMDF" env >/dev/null 2>&1 ); echo "  manual nprobe started again"; }
  check ;;
*) sed -n '2,20p' "$0"; exit 0 ;;
esac
summary; rm -f $SUM
