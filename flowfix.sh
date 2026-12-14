#!/bin/bash
# flowfix - Sycope gets no flows from this probe: find out why and fix the nprobe side.
#   bash flowfix.sh check   READ-ONLY: nprobe running? licence, template intact, PF_RING ring counting,
#                           packets leaving to the collector, disk, reboot, factory nprobe.service
#   bash flowfix.sh fix     start/restart nprobe with the exact saved argv, then check again
#   bash flowfix.sh unit    install nprobe-sycope.service from the saved argv so nprobe survives a reboot
# The argv is the one saved before the 2026-12-09 upgrade: /root/ntopup/nprobe.cmdline (NUL-separated).
# Never touches n2disk or the licence files.
set -u
CMDF=${CMDF:-/root/ntopup/nprobe.cmdline}; ST=/root/flowfix; mkdir -p $ST
LOG=$ST/flowfix-$(date +%Y%m%d-%H%M%S).log; exec > >(tee -a $LOG) 2>&1
UNIT=nprobe-sycope.service
FAILS=0
hdr()  { echo; echo "=== $*"; }
ok()   { echo "  ok    $*"; }
bad()  { echo "  FAIL  $*"; FAILS=$((FAILS+1)); }
warn() { echo "  WARN  $*"; }
die()  { echo; echo "STOP: $*"; echo "log: $LOG"; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
[ -s "$CMDF" ] || die "$CMDF missing: no saved nprobe command line (copy it from the running nprobe: cp /proc/<pid>/cmdline $CMDF)"
arg()  { tr '\0' '\n' < "$CMDF" | awk -v o="$1" 'f{print; exit} $0==o{f=1}'; }   # value after option $1
COLL=$(arg -n); IFACE=$(arg -i); CHOST=${COLL%:*}; CPORT=${COLL##*:}
pids() { pgrep -x nprobe; }
ring() { local p; for p in $(pids); do ls /proc/net/pf_ring/ 2>/dev/null | grep -E "^$p-" ; done; }
ringpk() { awk -F': *' '/^Tot Packets/{print $2}' /proc/net/pf_ring/$1 2>/dev/null; }
tplargs() { tr '\0' '\n' < /proc/$1/cmdline | grep -c '%'; }
sent() { timeout ${1:-10} tcpdump -ni any -c 20 "udp and dst host $CHOST and dst port $CPORT" 2>/dev/null | wc -l; }

check() {
  FAILS=0
  hdr "host"; echo "  $(hostname)  $(date '+%F %T %Z')  up $(uptime -p)  (boot $(uptime -s))"
  echo "  collector from saved argv: $COLL   capture interface: $IFACE"
  df -P / /storage/pcaps 2>/dev/null | awk 'NR>1{u=$5+0; printf "  disk %-22s %s used\n", $6, $5; if(u>=98) f=1} END{exit f}' || bad "a filesystem is full"

  hdr "nprobe processes"
  P=$(pids)
  if [ -z "$P" ]; then bad "no nprobe running: no flows go to Sycope (after a reboot it does not start by itself unless '$UNIT' is installed)"
  else for p in $P; do
      u=$(ps -o unit= -p $p 2>/dev/null | tr -d ' '); c=$(tr '\0' ' ' < /proc/$p/cmdline | cut -c1-110)
      echo "  pid $p  started $(ps -o lstart= -p $p)  unit ${u:-none}"; echo "    $c"
      if tr '\0' '\n' < /proc/$p/cmdline | grep -qx -- "$COLL"; then
        n=$(tplargs $p); [ "$n" = 1 ] && ok "pid $p: exports to $COLL, template is one argument" ||
          bad "pid $p: template split into $n arguments (typed by hand): Sycope gets almost empty flows"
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
  ip -br link show "$IFACE" 2>/dev/null | sed 's/^/  /'

  hdr "export to $COLL"
  echo "  route: $(ip route get $CHOST 2>/dev/null | head -1)"
  if have_tcpdump; then n=$(sent 10)
    [ "$n" -gt 0 ] && ok "$n flow packets left for $COLL in 10 s" || bad "no flow packets leave for $COLL in 10 s"
  else warn "tcpdump missing: cannot see the export"; fi
  journalctl --since "-15min" --no-pager 2>/dev/null | grep -E 'nprobe\[' | grep -E 'Flow export stats|drop stats' | tail -2 | sed 's/^/  /'

  echo; if [ $FAILS = 0 ]; then
    echo "PROBE SIDE OK: flows leave for $COLL. If Sycope still shows nothing, look at Sycope:"
    echo "  - flow sources / devices: last seen of this probe, a NEW unassigned source (nprobe 11.2 since 2026-12-09"
    echo "    sends a new Source ID / template), template or parse errors in the collector"
    echo "  - do the other flow sources stop too? then it is Sycope itself (disk, services), not the probe"
  else echo "PROBE SIDE: $FAILS problem(s). Fix: bash flowfix.sh fix"; fi; }
have_tcpdump() { command -v tcpdump >/dev/null 2>&1; }

start_nprobe() {
  if systemctl cat $UNIT >/dev/null 2>&1 && systemctl is-enabled --quiet $UNIT; then systemctl restart $UNIT
  else ( cd /root && xargs -0 -a "$CMDF" env >/dev/null 2>&1 ); fi
  sleep 8; }

case ${1:-check} in
check) check ;;
fix)
  hdr "fix"
  systemctl is-active --quiet nprobe.service 2>/dev/null && { systemctl stop nprobe.service; systemctl disable nprobe.service 2>/dev/null; echo "  stopped + disabled factory nprobe.service"; }
  need=0; P=$(pids)
  [ -z "$P" ] && need=1
  for p in $P; do tr '\0' '\n' < /proc/$p/cmdline | grep -qx -- "$COLL" || continue
    [ "$(tplargs $p)" = 1 ] || need=1; done
  [ -n "$P" ] && [ -z "$(ring)" ] && need=1
  if [ $need = 0 ] && have_tcpdump && [ "$(sent 10)" = 0 ]; then need=1; fi
  if [ $need = 1 ]; then
    [ -n "$P" ] && { echo "  stopping nprobe: $P"; systemctl stop $UNIT 2>/dev/null; pkill -x nprobe; sleep 3; pkill -9 -x nprobe 2>/dev/null; }
    echo "  starting nprobe with the saved argv ($CMDF)"; start_nprobe
  else echo "  nprobe looks fine, nothing restarted"; fi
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
  P=$(pids); [ -n "$P" ] && { echo "  stopping manual nprobe: $P"; pkill -x nprobe; sleep 3; pkill -9 -x nprobe 2>/dev/null; }
  systemctl enable --now $UNIT; sleep 8
  systemctl is-active --quiet $UNIT && ok "$UNIT active and enabled (starts at boot)" || {
    journalctl -u $UNIT -n 20 --no-pager | sed 's/^/  /'; bad "$UNIT did not start; back to the manual way:"
    systemctl disable --now $UNIT; ( cd /root && xargs -0 -a "$CMDF" env >/dev/null 2>&1 ); echo "  manual nprobe started again"; }
  check ;;
*) sed -n '2,8p' "$0" ;;
esac
echo "log: $LOG"
