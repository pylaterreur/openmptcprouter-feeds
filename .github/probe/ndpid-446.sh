#!/bin/bash
# Runs in the probe-ndpid-446 workflow (GitHub ubuntu-24.04 runner), as root. Ysurac/openmptcprouter-feeds#446
# against develop's pins since d16cd6bd: nDPId ea6f4389 with libnDPI d3f6feae
# (NDPI_COMMIT_HASH). nDPId from its GitHub archive (no .git), so its build
# script downloads nDPI at NDPI_COMMIT_HASH, as the OpenWrt package build does.
# Configs: develop's ndpid/files/ndpid.conf (afadef2b) and #446's (a2799171).
#  1. nDPIsrvd, then `nDPId -f <conf> -i lo -c <collector>` for 15 s;
#  2. nDPId-test with the whole file over every capture of nDPI's
#     tests/cfgs/default/pcap.
set -u
R=${PROBE_DIR:?}
RES=$R/results/n
L=$R/logs/n
mkdir -p $RES $L
exec > >(tee $L/lane.log) 2>&1
log() { echo "$(date -u +%FT%TZ) $*"; }
fin() { echo "$1" >> $RES/steps.txt; touch $R/n.DONE; exit 0; }
NDPID=ea6f438989e89022151f89e0adf9e2741be890d6
NDPI=d3f6feaee425a0897bc958509f8f6337c759841d
cd $R
timeout 300 wget -q -O ndpid.zip https://github.com/utoni/nDPId/archive/$NDPID.zip || fin "FAILED nDPId download"
cp $R/up/ndpid.conf.develop $RES/ndpid.conf.develop
cp $R/up/ndpid.conf.fixed $RES/ndpid.conf.fixed
diff $RES/ndpid.conf.develop $RES/ndpid.conf.fixed > $RES/conf.diff
W=$R/nb
rm -rf $W && mkdir -p $W && unzip -q $R/ndpid.zip -d $W || fin "FAILED unzip"
B=$W/nDPId-$NDPID
( cd $B &&
  NDPI_COMMIT_HASH=$NDPI timeout 2400 cmake -S . -B build -DBUILD_NDPI=ON -DENABLE_SANITIZER=OFF \
	-DENABLE_ZLIB=ON -DBUILD_EXAMPLES=OFF -DENABLE_SYSTEMD=OFF -DCMAKE_BUILD_TYPE=Release &&
  NDPI_COMMIT_HASH=$NDPI timeout 2400 cmake --build build -j"$(nproc)" ) > $L/build.log 2>&1
echo "build nDPId ${NDPID:0:8} + nDPI ${NDPI:0:8} rc=$?: $(ls $B/build/ | grep -E '^nDPI' | tr '\n' ' ')" >> $RES/steps.txt
grep -m1 -E 'archive/[0-9a-f]{40}\.zip' $L/build.log >> $RES/steps.txt
P=$B/libnDPI/tests/cfgs/default/pcap
[ -d $P ] || fin "FAILED no capture set at $P"

#### 1. the daemon ####
mkdir -p /run/ndpid-od
for conf in develop fixed; do
	rm -f /run/ndpid-od/*.sock
	$B/build/nDPIsrvd -c /run/ndpid-od/collector.sock -s /run/ndpid-od/distributor.sock -l > $RES/daemon-$conf-srvd.log 2>&1 &
	SP=$!
	sleep 2
	chmod 0777 /run/ndpid-od/collector.sock 2>/dev/null
	timeout -s INT 15 $B/build/nDPId -f $RES/ndpid.conf.$conf -i lo -c /run/ndpid-od/collector.sock -l > $RES/daemon-$conf.log 2>&1
	rc=$?
	kill $SP 2>/dev/null; wait $SP 2>/dev/null
	echo "daemon $conf: rc=$rc (124 or 130 = still running when stopped after 15 s); $(grep -m1 -E 'malformed|Could not set nDPI configuration' $RES/daemon-$conf.log)" >> $RES/steps.txt
done

#### 2. nDPId-test, whole file, every capture ####
echo "captures: $(ls $P | wc -l) from libnDPI ${NDPI:0:8} tests/cfgs/default/pcap" >> $RES/steps.txt
run_one() {  # VARIANT BIN PCAP CONF
	local v=$1 bin=$2 p=$3 c=$4 b o rc
	b=$(basename "$p"); o=$RES/$v/$b
	timeout -s KILL 300 "$bin" "$p" "$c" > "$o.out" 2> "$o.err"
	rc=$?
	echo "$b rc=$rc $(grep -c -E 'malformed|Could not set nDPI configuration' "$o.out" "$o.err" | awk -F: '{s+=$2} END {print "config_errors=" s}')" >> $RES/$v.rc
}
export -f run_one; export RES
for conf in develop fixed; do
	v=test-$conf
	mkdir -p $RES/$v; : > $RES/$v.rc
	ls -d $P/* | xargs -P "$(nproc)" -I{} bash -c 'run_one "$@"' _ $v $B/build/nDPId-test {} $RES/ndpid.conf.$conf
	sort -o $RES/$v.rc $RES/$v.rc
	echo "$v: $(wc -l < $RES/$v.rc) captures; exit codes: $(awk '{print $2}' $RES/$v.rc | sort | uniq -c | tr -s ' \n' ' '); with nDPI config errors: $(grep -vc 'config_errors=0' $RES/$v.rc)" >> $RES/steps.txt
	awk '$2!="rc=0"' $RES/$v.rc | head -5 | sed "s/^/  $v nonzero: /" >> $RES/steps.txt
	mkdir -p $RES/kept && cp $RES/$v/1kxun.pcap.out $RES/kept/$v-1kxun.out 2>/dev/null
	grep -h -m3 -E '"(ndpi|flow)_?[a-z_]*":|detected_protocol|"proto":' $RES/$v/tls*.out 2>/dev/null | head -3 | cut -c1-300 | sed "s/^/  $v sample: /" >> $RES/steps.txt
	tar -C $RES -cf - $v | zstd -q -o $RES/$v.tar.zst && rm -rf $RES/$v
done
log "done"
fin "LANE-N-DONE"
