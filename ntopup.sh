#!/bin/bash
# ntopup - offline upgrade of the ntop stack on Ubuntu 24.04 without apt, from debs/ntop-24.04 (ntop apt-stable):
#   ndpi 6.0.0, pfring + pfring-dkms 9.4.0, ntop-license, n2disk 3.10, nprobe 11.2 (n2disk and nprobe need the
#   same exact pfring, so they go together). PF_RING 9.4.0 has the fix for "every packet once per netns" (5 copies).
#   bash ntopup.sh check     READ-ONLY for the system: what changes, blockers, trial build of the new pf_ring
#                            module in a temp dir (capture keeps running)
#   bash ntopup.sh install   IN THE WINDOW: backup, stop capture, dpkg -i, load the new module, start, report,
#                            print what is needed for the licences
#   bash ntopup.sh licence   SystemID / version / licence state of n2disk and nprobe + request text
#   bash ntopup.sh after     after the new licences are in place: restart capture, licence, recording, ratio
# depcheck.py checks every dependency against installed packages + the bundle (dpkg --dry-run misses missing libraries).
# Licence files (/etc/*.license) are never moved or deleted, only copied to the backup.
# Logs and backups: /root/ntopup/
set -u
HERE=$(cd "$(dirname "$0")" && pwd); B=$HERE/debs/ntop-24.04; ST=/root/ntopup; mkdir -p $ST; K=${KREL:-$(uname -r)}
TS=$(date +%Y%m%d-%H%M%S); LOG=$ST/ntopup-$TS.log; exec > >(tee -a $LOG) 2>&1
NTOP="ndpi pfring pfring-dkms ntop-license n2disk nprobe"
UNITRE='^(n2disk|nprobe|cento|zbalance|disk2n|disk2disk|cluster|bgp_server)'
have() { command -v $1 >/dev/null 2>&1; }
die()  { echo; echo "STOP: $*"; echo "log: $LOG"; exit 1; }
hdr()  { echo; echo "=== $*"; }
ok()   { echo "  ok    $*"; }
bad()  { echo "  FAIL  $*"; FAILS=$((FAILS+1)); }
warn() { echo "  WARN  $*"; }
FAILS=0
[ $(id -u) = 0 ] || die "run as root"
inst()  { dpkg-query -W -f='${db:Status-Status} ${Version}' "$1" 2>/dev/null | awk '$1=="installed"{print $2}'; }
debs()  { for f in $B/*.deb; do echo "$(dpkg-deb -f $f Package) $(dpkg-deb -f $f Version) $f"; done; }
newv()  { debs | awk -v p=$1 '$1==p{print $2}'; }
PFV=$(dpkg-deb -f $B/pfring-dkms_*.deb Version 2>/dev/null)
units() { systemctl list-units --type=service --all --no-legend --plain 2>/dev/null | awk '{print $1}' | grep -E "$UNITRE" | grep -v '@\.service$'; }
running() { systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}' | grep -E "$UNITRE"; }
execbin() { systemctl show -p ExecStart --value "$1" 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -1; }
loaded() { sed -n 's/^PF_RING Version *: *//p' /proc/net/pf_ring/info 2>/dev/null; }
netns() { ls -l /proc/*/ns/net 2>/dev/null | awk '{print $NF}' | sort -u | wc -l; }
ratio() {   # ring packets vs driver rx of the ring's NICs, 10 s; 1.0x = fixed, ~N = once per netns (the bug)
  local f d0 d1 p0 p1 devs n=0
  for f in /proc/net/pf_ring/[0-9]*-*; do [ -r "$f" ] || continue
    devs=$(awk -F': *' '/^Bound Device/{print $2}' "$f" | tr ',' ' '); [ -z "$devs" ] && continue; n=1
    d0=0; for i in $devs; do d0=$((d0 + $(cat /sys/class/net/$i/statistics/rx_packets 2>/dev/null || echo 0))); done
    p0=$(awk -F': *' '/^Tot Packets/{print $2}' "$f"); sleep 10
    d1=0; for i in $devs; do d1=$((d1 + $(cat /sys/class/net/$i/statistics/rx_packets 2>/dev/null || echo 0))); done
    p1=$(awk -F': *' '/^Tot Packets/{print $2}' "$f")
    awk -v a="$(awk -F': *' '/^Appl. Name/{print $2}' "$f")" -v dv="$devs" -v d=$((d1-d0)) -v p=$((p1-p0)) \
      'BEGIN{printf "  %-10s %-16s driver %9.0f pps  ring %9.0f pps  ratio %.2fx\n", a, dv, d/10, p/10, (d>0?p/d:0)}'
  done; [ $n = 1 ] || echo "  (no PF_RING ring open: n2disk/nprobe not capturing)"; }
licinfo() {  # one block per product: version, SystemID, licence line
  local b out
  for b in $( { for u in $(units); do basename "$(execbin $u)"; done; echo n2disk; } | grep -E '^n2disk' | sort -u); do
    have $b || { echo "  $b: not installed"; continue; }
    out=$(sh -c "timeout 30 $b -V 2>&1")
    echo "  $b:"; echo "$out" | grep -iE 'n2disk.*v\.?[0-9]|version|SystemID|System Id|Licen|Edition|Maint' | sed -E 's/^\s*/    /' | head -8
  done
  if have nprobe; then out=$(sh -c "timeout 30 nprobe --version 2>&1")
    echo "  nprobe:"; echo "$out" | grep -iE '^(Version|SystemID|Licen|Edition|Maint)|nprobe v' | sed 's/^/    /' | head -8
  else echo "  nprobe: not installed"; fi; }
sysid() { sh -c "timeout 30 $1 2>&1" | sed -n 's/.*System *I[Dd]: *\([^ ]*\).*/\1/p' | head -1; }
request() {
  local nv pv ns ps
  nv=$(sh -c "timeout 30 n2disk -V 2>&1" | sed -n 's/^Version: *//p' | head -1); pv=$(sh -c "timeout 30 nprobe --version 2>&1" | sed -n 's/^Version: *//p' | head -1)
  nv=${nv:-$(inst n2disk)}; pv=${pv:-$(inst nprobe)}; ns=$(sysid "n2disk -V"); ps=$(sysid "nprobe --version")
  hdr "LICENCE REQUEST (photo this)"
  echo "  host     $(hostname)   $(date +%Y-%m-%d)"
  echo "  n2disk   version $nv   SystemID ${ns:-(not readable: n2disk -V)}"
  echo "  nprobe   version $pv   SystemID ${ps:-(not readable: nprobe --version)}"
  echo "  each product needs its own licence for its own SystemID and this version (n2disk $(echo $nv | cut -d. -f1,2), nprobe $(echo $pv | cut -d. -f1,2))"
  echo "  put them in /etc/n2disk.license and /etc/nprobe.license, then: bash ntopup.sh after"; }

# --- selection: all ntop debs, other debs only when that package is not installed at all
select_debs() {
  SEL=""; ADD=""
  while read -r p v f; do
    case " $NTOP " in *" $p "*) SEL="$SEL $f"; continue;; esac
    [ -z "$(inst $p)" ] && { SEL="$SEL $f"; ADD="$ADD $p"; }
  done < <(debs); }
ignore_opts() {   # pfring-dkms wants linux-headers-generic and sbsigntool; the headers of the running kernel are enough
  IGN=""; [ -z "$(inst linux-headers-generic)" ] && [ -d /lib/modules/$K/build ] && IGN="linux-headers-generic"
  [ -n "$IGN" ] && echo "--ignore-depends=$IGN"; }

preflight() {
  hdr "host"
  . /etc/os-release; echo "  $PRETTY_NAME, kernel $K, $(nproc) CPU"
  [ "${VERSION_ID:-}" = 24.04 ] && ok "Ubuntu 24.04" || bad "these debs are for Ubuntu 24.04, this is ${VERSION_ID:-?}"
  [ "$(dpkg --print-architecture)" = amd64 ] && ok "amd64" || bad "not amd64"
  ( cd $B && sha256sum -c --quiet SHA256SUMS ) && ok "bundle checksums ($(ls $B/*.deb | wc -l) debs)" || bad "bundle checksum mismatch: git pull again"
  if df -Pm / /var /usr 2>/dev/null | awk 'NR>1 && $4<1024{print "  FAIL  only " $4 " MB free on " $6; f=1} END{exit f}'; then ok "disk space"; else FAILS=$((FAILS+1)); fi

  hdr "ntop packages: installed -> new"
  for p in $NTOP; do printf "  %-13s %-22s -> %s\n" $p "$(inst $p || true)" "$(newv $p)"; done
  printf "  %-13s %s\n" "loaded" "pf_ring $(loaded)"
  [ -n "$(inst n2disk)" ] || warn "n2disk not installed now: it will be installed"
  [ -n "$(inst nprobe)" ] || warn "nprobe not installed now: it will be installed and its nprobe.service enabled"

  select_debs
  hdr "other packages the bundle adds (not installed now)"; [ -n "$ADD" ] && echo "  $ADD" || echo "  none"

  hdr "dkms / kernel"
  have dkms && ok "dkms $(dkms --version 2>/dev/null | awk '{print $NF}')" || bad "dkms missing: the new pf_ring module cannot be built"
  have gcc && have make && ok "gcc + make" || bad "gcc or make missing"
  [ -d /lib/modules/$K/build ] && ok "kernel headers for $K" || bad "no headers for the running kernel $K (/lib/modules/$K/build)"
  dkms status pfring 2>/dev/null | sed 's/^/  dkms: /'
  if [ -d /lib/modules/$K/build ] && have dkms; then
    if [ -f $ST/trial.$PFV.$K.ok ]; then ok "trial build of pfring $PFV for $K passed earlier"
    else
      echo "  trial build of pfring $PFV for $K in a temp dir (1-2 min, nothing is installed or loaded) ..."
      T=$(mktemp -d); mkdir -p $T/tree; dpkg-deb -x $B/pfring-dkms_*.deb $T/x
      if dkms add -m pfring -v $PFV --sourcetree $T/x/usr/src --dkmstree $T/tree >$ST/trial.log 2>&1 &&
         dkms build -m pfring -v $PFV -k $K --sourcetree $T/x/usr/src --dkmstree $T/tree >>$ST/trial.log 2>&1 &&
         find $T/tree -name 'pf_ring.ko*' | grep -q .; then
        ok "pf_ring $PFV builds on $K"; touch $ST/trial.$PFV.$K.ok
      else tail -15 $ST/trial.log | sed 's/^/    /'; bad "trial build failed (log $ST/trial.log): do NOT install, the old module would be gone"; fi
      rm -rf $T
    fi
  fi

  hdr "dependencies (installed + bundle)"
  if ! have python3; then warn "no python3: falling back to dpkg --dry-run, which can miss a missing library"
    DEBIAN_FRONTEND=noninteractive dpkg --dry-run -i $(ignore_opts) $SEL >$ST/deps.log 2>&1 && ok "dpkg dry run clean" || { tail -15 $ST/deps.log; bad "dpkg dry run reports problems"; }
  elif python3 -I $HERE/depcheck.py "$(ignore_opts | sed 's/^--ignore-depends=//')" $SEL >$ST/deps.log 2>&1; then ok "every dependency is satisfied"
  else cat $ST/deps.log | head -20; bad "missing dependencies: dpkg would leave n2disk/nprobe unconfigured, do not install"; fi
  hdr "capture units"
  for u in $(units); do b=$(execbin $u)
    printf "  %-32s %-9s %-9s %s\n" $u "$(systemctl is-active $u)" "$(systemctl is-enabled $u 2>/dev/null)" "$b"
    case "$(basename "$b")" in n2disk*|disk2n|disk2disk) dpkg-deb -c $B/n2disk_*.deb | grep -q "\./usr/bin/$(basename "$b")\$" ||
      bad "$u runs $(basename "$b"), which n2disk 3.10 no longer ships (only n2disk n2disk1g n2disk5g): change ExecStart";; esac
  done
  ls /etc/n2disk/n2disk-*.start >/dev/null 2>&1 && warn "/etc/n2disk/n2disk-*.start exist: the n2disk package will kill -9 n2disk and migrate them to n2disk@"
  echo "  network namespaces: $(netns) (with the bug each packet reaches the rings this many times)"
  hdr "ratio now (10 s per ring)"; ratio
  hdr "licences now"; ls -l /etc/*.license 2>/dev/null | sed 's/^/  /'; licinfo
  hdr "old ntop debs on this host (only way back to the old versions)"
  o=$(ls /var/cache/apt/archives/{pfring,pfring-dkms,n2disk,nprobe,ndpi,ntop-license}_*.deb 2>/dev/null)
  [ -n "$o" ] && echo "$o" | sed 's/^/  /' || echo "  none: no rollback to the old versions, only forward"
  echo; [ $FAILS = 0 ] && echo "PREFLIGHT OK" || echo "PREFLIGHT: $FAILS FAIL(s) - do not install"; }

case ${1:-check} in
check) preflight ;;

install)
  preflight; [ $FAILS = 0 ] || die "preflight failed, nothing changed"
  echo; read -r -p "Stop capture now and install? Type YES: " a; [ "$a" = YES ] || die "not confirmed, nothing changed"
  hdr "backup -> $ST/backup-$TS"
  BK=$ST/backup-$TS; mkdir -p $BK/etc $BK/units
  cp -p /etc/*.license* $BK/etc/ 2>/dev/null; ls $BK/etc | sed 's/^/  licence copy: /'
  for d in /etc/n2disk /etc/nprobe /etc/pf_ring /etc/cluster; do [ -d $d ] && cp -a $d $BK/etc/; done
  for f in /etc/systemd/system/*.service /lib/systemd/system/*.service; do case "${f##*/}" in
    n2disk*|nprobe*|pf_ring*|cluster*|disk2*|bgp_server*) cp -p $f $BK/units/;; esac; done 2>/dev/null
  for u in $(units); do systemctl cat $u > $BK/units/$u.cat 2>/dev/null; done
  dpkg -l > $BK/dpkg-l.txt
  m=$(modinfo -F filename pf_ring 2>/dev/null); [ -f "$m" ] && cp -p $m $BK/pf_ring.ko.old && echo "  old module: $m"
  for p in $NTOP; do [ -n "$(inst $p)" ] && dpkg -L $p; done 2>/dev/null | while read -r f; do [ -f "$f" ] && echo "$f"; done |
    tar -czf $BK/old-ntop-files.tgz -T - 2>/dev/null; echo "  old package files: $BK/old-ntop-files.tgz ($(du -h $BK/old-ntop-files.tgz | cut -f1))"
  ( licinfo ) > $BK/licence.before 2>&1
  hdr "ratio before"; ratio | tee $BK/ratio.before
  U=$(running | tr '\n' ' '); echo "$U" > $ST/units; echo "$U" > $BK/units.running
  hdr "stop: $U"; [ -n "${U// }" ] && systemctl stop $U

  hdr "dpkg -i (noninteractive, keep modified configs)"
  select_debs
  DEBIAN_FRONTEND=noninteractive dpkg -i --force-confold $(ignore_opts) $SEL >$ST/dpkg-$TS.log 2>&1; rc=$?
  grep -E '^(Unpacking|Setting up|dpkg:|Building|Error|DKMS|Failure)|error' $ST/dpkg-$TS.log | sed 's/^/  /' | tail -40
  if [ $rc != 0 ]; then
    echo; echo "!! dpkg failed (rc $rc, log $ST/dpkg-$TS.log). Package state:"; for p in $NTOP; do printf "  %-13s %s\n" $p "$(dpkg-query -W -f='${db:Status-Abbrev} ${Version}' $p 2>/dev/null)"; done
    echo "  module on disk: $(modinfo -F filename pf_ring 2>/dev/null || echo NONE)   loaded: $(loaded)"
    echo "  nothing more is done. Units stopped: $U  (start again: systemctl start $U)"
    die "send a photo of this screen"
  fi
  ok "packages installed"

  hdr "pf_ring module"
  systemctl stop $U $(running | tr '\n' ' ') 2>/dev/null   # postinst may have restarted nprobe / n2disk@
  echo "  on disk: $(modinfo -F version pf_ring 2>/dev/null)  $(modinfo -F filename pf_ring 2>/dev/null)"
  if [ "$(loaded | awk '{print $1}')" != "${PFV%.*}" ]; then
    r=$(awk '$1=="pf_ring"{print $3}' /proc/modules)
    if [ "${r:-0}" != 0 ]; then ls /proc/net/pf_ring/ | grep -E '^[0-9]+-' | sed 's/^/  ring still open: /'
      bad "pf_ring is still in use, not reloaded (old module stays loaded until reboot)"
    elif systemctl cat pf_ring.service >/dev/null 2>&1 && [ -s /etc/pf_ring/pf_ring.conf ]; then
      systemctl restart pf_ring || bad "systemctl restart pf_ring failed: journalctl -u pf_ring -n 30"
    else rmmod pf_ring 2>/dev/null; modprobe pf_ring || bad "modprobe pf_ring FAILED: capture down. Old module: insmod $BK/pf_ring.ko.old"; fi
  fi
  echo "  loaded:  $(loaded)"; [ "$(loaded | awk '{print $1}')" = "${PFV%.*}" ] && ok "new pf_ring loaded (has the netns fix)"
  systemctl is-enabled pf_ring >/dev/null 2>&1 && echo "  pf_ring.service: $(systemctl is-active pf_ring)"

  hdr "changed configs / units (vs backup)"
  for f in $BK/units/*.service; do [ -f "$f" ] || continue; c=/etc/systemd/system/${f##*/}; [ -f $c ] || c=/lib/systemd/system/${f##*/}
    cmp -s $f $c || { echo "  CHANGED $c (old: $f)"; diff $f $c | head -8 | sed 's/^/      /'; }; done
  for d in n2disk nprobe pf_ring cluster; do [ -d $BK/etc/$d ] && diff -rq $BK/etc/$d /etc/$d 2>/dev/null | grep -v '^Only in /etc' | sed 's/^/  /'; done
  ls /etc/nprobe/*.dpkg-* /etc/n2disk/*.dpkg-* 2>/dev/null | sed 's/^/  new default kept aside: /'
  for p in /etc/*.license; do [ -f "$p" ] && cmp -s "$p" "$BK/etc/${p##*/}" && ok "licence file unchanged: $p"; done
  systemctl daemon-reload

  hdr "start: $U"; [ -n "${U// }" ] && systemctl start $U; sleep 15
  for u in $U; do s=$(systemctl is-active $u); printf "  %-32s %s\n" $u $s
    [ "$s" = active ] || journalctl -u $u -n 40 --no-pager 2>/dev/null | grep -iE 'licen|error|fail' | tail -2 | sed 's/^/      /'; done
  echo "  (without licences for the new versions n2disk/nprobe stop or run limited: expected until 'after')"
  for u in $(units); do b=$(execbin $u); [ -n "$b" ] && [ ! -x "$b" ] && bad "$u: $b does not exist any more"; done
  hdr "licences now"; licinfo
  request
  hdr "versions now"; for p in $NTOP; do printf "  %-13s %s\n" $p "$(inst $p)"; done
  [ $FAILS = 0 ] && echo && echo "INSTALL DONE. Next: licences, then bash ntopup.sh after" ;;

licence) hdr "licences"; licinfo; request ;;

after)
  U=$(cat $ST/units 2>/dev/null); [ -n "$U" ] || U=$(units | tr '\n' ' ')
  hdr "licence files"; ls -l /etc/*.license 2>/dev/null | sed 's/^/  /'
  hdr "licences"; licinfo
  hdr "restart: $U"; [ -n "${U// }" ] && systemctl restart $U; sleep 20
  for u in $U; do s=$(systemctl is-active $u); printf "  %-32s %s\n" $u $s
    [ "$s" = active ] || journalctl -u $u -n 40 --no-pager 2>/dev/null | grep -iE 'licen|error|fail' | tail -3 | sed 's/^/      /'; done
  hdr "pf_ring"; echo "  loaded: $(loaded)   netns: $(netns)"
  hdr "ratio (expected ~1.0x)"; ratio
  hdr "recording (newest in n2disk dump dirs)"
  for d in $(grep -hE '^\s*(-o|--dump-directory)[= ]' /etc/n2disk/*.conf 2>/dev/null | sed -E 's/^\s*(-o|--dump-directory)[= ]+//' | sort -u); do
    echo "  $d: $(ls -t $d 2>/dev/null | head -1)  ($(stat -c %y "$d/$(ls -t $d 2>/dev/null | head -1)" 2>/dev/null | cut -d. -f1))  now $(date +%T)"; done
  hdr "versions"; for p in $NTOP; do printf "  %-13s %s\n" $p "$(inst $p)"; done ;;

*) sed -n '2,12p' $0 ;;
esac
echo "log: $LOG"
