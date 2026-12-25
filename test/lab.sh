#!/bin/bash
# Test pve-npiv with real VMs and the software SAN of san.sh.  Run it as root
# on a Proxmox VE machine that nobody depends on, with pve-npiv installed and
# fcswitch in the PATH.
#
#   lab.sh GUEST.raw         run all stages
#   lab.sh GUEST.raw STAGE...    setup zoning boot host paths reservations
#                                change lifecycle copies remove
#
# GUEST.raw is the disk image of a Linux with qemu-guest-agent, sg3-utils and
# lsblk that boots with a BIOS from the first disk.  The VMs 901 to 903 belong
# to this test and are deleted.
#
# Copyright (c) 2026 Moritz Mantel
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u

here=$(cd "$(dirname "$0")" && pwd)
san() { "$here/san.sh" "$@"; }
work=/var/tmp/pve-npiv-lab
log=$work/out
A=901 B=902 C=903
d=/dev/disk/by-npiv
via="--via 200002fc00000000 --via 200002fc00000002"
count=0 failed=0

check() {
    local text=$1
    shift
    count=$((count + 1))
    if "$@" > $log 2>&1; then
        echo "ok $count - $text"
    else
        failed=$((failed + 1))
        echo "not ok $count - $text"
        tail -n 20 $log | sed 's/^/#   /'
    fi
}
not() { ! "$@"; }
# refused PATTERN COMMAND...: the command fails with this message
refused() {
    local pattern=$1
    shift
    if "$@" > $work/refused 2>&1; then return 1; fi
    cat $work/refused
    grep -q -- "$pattern" $work/refused
}
# guest VMID COMMAND: run a command in the guest
guest() {
    qm guest exec "$1" --timeout 60 -- bash -c "$2" | perl -MJSON::PP -0777 -ne '
        $r = decode_json($_); print $r->{"out-data"} // "", $r->{"err-data"} // ""; exit($r->{exitcode} // 99)'
}
up() {
    local _
    for _ in $(seq 90); do
        qm agent "$1" ping > /dev/null 2>&1 && return
        sleep 1
    done
    return 1
}
wwn() { sed -n "s/^$2: \([^ ]*\).*/\1/p" /etc/pve/pve-npiv/"$1".conf | tr -d :; }
map() { san map a "$(wwn "$1" port0)" "$2" "$3"; san map b "$(wwn "$1" port1)" "$2" "$3"; }
unmap() { san unmap a "$(wwn "$1" port0)" "$2"; san unmap b "$(wwn "$1" port1)" "$2"; }
link() { san switch "$1" port 1 "$2"; }
vports() { grep -l "$(wwn "$1" wwnn)" /sys/class/fc_vports/*/node_name; }
maps() { grep -l "$(wwn "$1" wwnn)" /sys/block/dm-*/dm/uuid; }
# sizes of the disks in the guest, in MiB
disks() { guest "$1" "lsblk -dbno NAME,TYPE,SIZE | awk '\$2 == \"disk\" {printf \"%s \", \$3 / 1048576}'"; }
is() { echo "$1"; [ "${1% }" = "$2" ]; }

setup() {
    [ -e /sys/class/net/fc0 ] || san up
    cp --sparse=always "$image" $work/boot-a.raw
    cp --sparse=always "$image" $work/boot-b.raw
    truncate -s 200M $work/grow.raw
    san disk boot-a $work/boot-a.raw
    san disk boot-b $work/boot-b.raw
    san disk data-a 256
    san disk data-b 128
    san disk vg 64
    san disk shared 32
    san disk grow $work/grow.raw
    local vm
    for vm in $A $B; do
        qm create $vm --name lab$vm --memory 512 --agent 1 --scsihw virtio-scsi-single --ostype l26 \
            --serial0 socket --vga serial0 > /dev/null
        # shellcheck disable=SC2086
        check "add ports to VM $vm" pve-npiv add $vm $via
    done
    check "attach without LUNs is refused" refused "does not show any LUN" pve-npiv attach $A
    map $A 0 boot-a
    map $A 1 data-a
    map $A 2 vg
    map $B 0 boot-b
    map $B 1 data-b
    check "attach all LUNs" pve-npiv attach $A
    check "attach LUNs by number" pve-npiv attach $B 0 1
    qm set $A --boot order=scsi0 > /dev/null
    qm set $B --boot order=scsi0 > /dev/null
}

# The switch of fabric a only connects ports that are in the same zone
zoning() {
    local storage=200002fc00000001
    san switch a zone default deny
    san switch a zone create lab$A "$(wwn $A port0)" $storage
    san switch a zone create lab$B "$(wwn $B port0)" 200002fc00000000
    check "VM $A has both paths in the zone of the storage" sh -c "pve-npiv rescan $A | grep '^1 .* 2 of 2'"
    check "VM $B has no path in fabric a without a zone" sh -c "pve-npiv rescan $B | grep '^1 .* 1 of 1'"
    san switch a zone add lab$B $storage
    check "VM $B has both paths after the change of its zone" sh -c "pve-npiv rescan $B | grep '^1 .* 2 of 2'"
}

boot() {
    check "start VM $A" qm start $A
    check "start VM $B" qm start $B
    check "VM $A boots from its LUN" up $A
    check "VM $B boots from its LUN" up $B
    local size=$(($(stat -c %s "$image") / 1048576))
    check "VM $A sees its LUNs and no others" is "$(disks $A)" "$size 256 64"
    check "VM $B sees its LUNs and no others" is "$(disks $B)" "$size 128"
    check "both VMs use the same port of the host" is "$(cat /sys/class/fc_vports/*/symbolic_name)" "$(
        printf 'VM %s port%s on %s\n' $A 0 "$(hostname)" $B 0 "$(hostname)" $A 1 "$(hostname)" $B 1 "$(hostname)")"
    check "the port of the host does not see the LUNs" not sh -c \
        'readlink -f /sys/block/sd* | grep /rport- | grep -v /vport-'
}

# The host does not touch the contents of the LUNs
host() {
    local vg id
    id=$(qm config $A | sed -n 's!^scsi2: \([^,]*\),.*!\1!p')
    qm shutdown $A > /dev/null
    pve-npiv login $A > /dev/null
    multipathd add map "npiv-${id##*/}" > /dev/null
    sleep 1
    vg='devices { global_filter = [ "a|.*|" ] }'
    vgcreate --config "$vg" labvg "$id" > /dev/null
    lvcreate --config "$vg" -an -Zn -n lv -l 100%FREE labvg > /dev/null
    check "the volume group of the VM can be found without the filter" vgs --config "$vg" labvg
    check "the host does not see the volume group of the VM" not vgs labvg
    pvs -a > $log
    check "the host does not see its disk" not grep npiv $log
    pve-npiv logout $A
    check "start VM $A" qm start $A
    check "VM $A is up" up $A
    udevadm settle
    vgchange -ay > /dev/null 2>&1
    check "the volume of the VM is not active on the host" not ls /dev/labvg /dev/mapper/labvg-lv
    check "no other links to the disks of the VMs" not sh -c \
        'find /dev/disk -type l -not -path "*/by-npiv/*" -printf "%p %l\n" | grep -w "sd[a-z]*[0-9]*\|dm-[0-9]*"'
    check "no partitions of multipath devices" not sh -c 'dmsetup ls | grep -- "-part"'
}

# Write and read back all the time, and note errors and pauses
load='
i=0 max=0
# The names of the disks can change with every start, so take the one of 256 MiB
disk=/dev/$(lsblk -dbno NAME,SIZE | awk "\$2 == 268435456 {print \$1}")
rm -f /run/stop /run/result
while [ ! -e /run/stop ]; do
    i=$((i + 1)) t=$(date +%s%N)
    head -c 4M /dev/urandom > /run/block
    dd if=/run/block of=$disk bs=1M seek=$((i % 60 * 4)) oflag=direct status=none || echo "write error" >> /run/result
    dd if=$disk of=/run/back bs=1M skip=$((i % 60 * 4)) count=4 iflag=direct status=none || echo "read error" >> /run/result
    cmp /run/block /run/back >> /run/result 2>&1
    t=$((($(date +%s%N) - t) / 1000000))
    [ $t -le $max ] || max=$t
    echo "$i rounds, longest $max ms" > /run/rounds
    sleep 0.05
done
'
paths() {
    guest $A "echo '$(echo "$load" | base64 -w 0)' | base64 -d > /run/load.sh; dmesg -C
        systemd-run -q --unit load bash /run/load.sh"
    sleep 3
    link a disable
    sleep 12
    check "fabric a is down" sh -c "pve-npiv luns $A | grep '1 of 2'"
    link a enable
    sleep 12
    check "fabric a is back" sh -c "! pve-npiv luns $A | grep '1 of 2'"
    link b disable
    sleep 12
    link a disable
    sleep 8
    link a enable
    link b enable
    sleep 12
    guest $A "touch /run/stop; sleep 1; cat /run/rounds; touch /run/result" | sed 's/^/# /'
    check "no errors while the paths went away and came back" guest $A "cat /run/result; test ! -s /run/result"
    check "no disk errors in the guest" guest $A "! dmesg | grep -i 'I/O error\|critical'"
    check "the file systems are still writable" guest $A "touch /root/x && sync"
}

reservations() {
    local a
    map $A 5 shared
    map $B 5 shared
    check "attach a LUN with reservations to VM $A" pve-npiv attach $A --reservations 5
    check "attach a LUN with reservations to VM $B" pve-npiv attach $B --reservations 5
    sleep 2
    a='x=/dev/$(lsblk -dbno NAME,SIZE | awk "\$2 == 33554432 {print \$1}");'
    check "VM $A registers and reserves" guest $A "$a sg_persist -o -G -S 0xaaaa \$x &&
        sg_persist -o -R -K 0xaaaa -T 5 \$x"
    check "VM $B sees the reservation" guest $B "$a sg_persist -i -r \$x | grep -i 'key=0xaaaa'"
    check "VM $B cannot write" guest $B "$a ! dd if=/dev/zero of=\$x bs=4k count=1 oflag=direct"
    check "VM $A can write" guest $A "$a dd if=/dev/zero of=\$x bs=4k count=1 oflag=direct"
    check "VM $B takes over" guest $B "$a sg_persist -o -G -S 0xbbbb \$x &&
        sg_persist -o -A -K 0xbbbb -S 0xaaaa -T 5 \$x && dd if=/dev/zero of=\$x bs=4k count=1 oflag=direct"
    check "VM $A cannot write any more" guest $A "$a ! dd if=/dev/zero of=\$x bs=4k count=1 oflag=direct"
    guest $B "$a sg_persist -o -C -K 0xbbbb \$x" > /dev/null
    check "detach the LUN from VM $A" pve-npiv detach $A 5
    check "detach the LUN from VM $B" pve-npiv detach $B 5
    unmap $A 5
    unmap $B 5
}

# size MIB: change the size of the LUN "grow"
size() {
    truncate -s "$1M" $work/grow.raw
    echo "fd_dev_size=$(($1 << 20))" > /sys/kernel/config/target/core/fileio_0/grow/control
}
change() {
    size 200
    map $A 7 grow
    check "rescan finds a new LUN" sh -c "pve-npiv rescan $A | grep '^7  *200 MiB'"
    check "attach it to the running VM" pve-npiv attach $A 7
    sleep 2
    check "the guest sees it" guest $A "lsblk -dbno SIZE | grep -x ' *$((200 << 20))'"
    size 300
    check "rescan finds the new size" sh -c "pve-npiv rescan $A | grep 'the size is 300 MiB now'"
    sleep 1
    check "the guest sees the new size" guest $A "lsblk -dbno SIZE | grep -x ' *$((300 << 20))'"
    check "the guest reads the end of the disk" guest $A \
        "dd if=/dev/\$(lsblk -dbno NAME,SIZE | awk '\$2 == $((300 << 20)) {print \$1}') bs=1M skip=299 | wc -c | grep $((1 << 20))"
    check "detach it from the running VM" pve-npiv detach $A 7
    sleep 1
    check "the guest does not see it any more" guest $A "! lsblk -dbno SIZE | grep -x ' *$((300 << 20))'"
    unmap $A 7
    pve-npiv rescan $A > $log
    check "the host does not see it any more" not grep "^7 " $log
}

lifecycle() {
    check "qm reboot" qm reboot $A
    check "VM $A is up" up $A
    guest $A "echo b > /proc/sysrq-trigger" > /dev/null 2>&1
    sleep 3
    check "VM $A is up after a reset" up $A
    kill -9 "$(cat /run/qemu-server/$A.pid)"
    sleep 5
    check "the ports are logged out after QEMU was killed" not vports $A
    link b disable
    check "start with one fabric" qm start $A
    check "VM $A is up" up $A
    link b enable
    sleep 10
    check "the other fabric is used when it is back" sh -c "pve-npiv luns $A | grep -c '2 of 2' | grep 3"
    check "stop" qm stop $A
    sleep 1
    check "the ports are logged out" not vports $A
    check "no multipath devices are left" not maps $A
    unmap $A 1
    check "a start without one of the LUNs is refused" refused "these LUNs are missing" \
        env PVE_NPIV_TIME_SCALE=0.2 qm start $A
    check "the ports are logged out after that" not vports $A
    map $A 1 data-a
    check "start with leftovers" sh -c "pve-npiv login $A && qm start $A"
}

copies() {
    local disk
    disk=$(qm config $B | sed -n 's/^scsi1: //p')
    check "clone is refused" refused "" qm clone $B $C
    check "backup" vzdump $B --dumpdir $work --mode snapshot
    check "restore as another VM" qmrestore $work/vzdump-qemu-$B-*.vma $C
    check "the copy has no LUNs" not grep "^scsi.*npiv" /etc/pve/qemu-server/$C.conf
    qm set $C --scsi1 "$disk" > /dev/null
    check "it does not start with a LUN of VM $B" refused "not the Fibre Channel port" qm start $C
    sed 's/^#.*//' /etc/pve/pve-npiv/$B.conf > /etc/pve/pve-npiv/$C.conf
    check "it does not start with the port names of VM $B" refused "belongs to VM $B, too" qm start $C
    rm /etc/pve/pve-npiv/$C.conf
    check "VM $B still runs" guest $B "touch /root/x && sync"
    qm destroy $C
}

remove() {
    local vm
    check "remove is refused while the VM runs" refused "is running" pve-npiv remove $B
    for vm in $A $B; do
        qm stop $vm
        check "remove the ports of VM $vm" pve-npiv remove $vm
        check "no disks are left in VM $vm" not grep "npiv" /etc/pve/qemu-server/$vm.conf
        qm destroy $vm
    done
    check "no virtual ports are left" not ls /sys/class/fc_vports/*/port_name
    check "no links are left" not find $d -type l -name '*-*'
    check "no multipath devices are left" not grep npiv /sys/block/dm-*/dm/uuid
    check "multipathd has forgotten the disks" not grep "^/npiv" /etc/multipath/wwids
    check "no configuration is left" not ls /etc/pve/pve-npiv/*.conf
}

if [ $# -lt 1 ] || [ ! -f "$1" ]; then
    sed -n '2,/^# Copyright/{/Copyright/!s/^# \{0,1\}//p}' "$0" 
    exit 2
fi
image=$1
shift
mkdir -p $work
[ $# -gt 0 ] || set -- setup zoning boot host paths reservations change lifecycle copies remove
for stage in "$@"; do
    echo "# $stage"
    $stage
done
echo "1..$count"
[ $failed -eq 0 ] || { echo "# $failed of $count tests failed"; exit 1; }
