#!/bin/bash
# Test pve-npiv with real VMs and the software SAN of san.sh.  Run it as root
# on a Proxmox VE machine that nobody depends on, with pve-npiv installed and
# fcswitch in the PATH.
#
#   lab.sh GUEST.raw         run all stages
#   lab.sh GUEST.raw STAGE...    setup zoning boot host paths reservations
#                                identity change lifecycle copies restore
#                                others remove
#
# GUEST.raw is the disk image of a Linux with qemu-guest-agent, sg3-utils and
# lsblk that boots with a BIOS from the first disk.
#
# This creates the VMs 901, 902 and 903 and DELETES them.  It does not start if
# there is a VM or a container with one of these numbers that this script has
# not created.
#
# Copyright (c) 2026 Moritz Mantel
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u

here=$(cd "$(dirname "$0")" && pwd)
san() { "$here/san.sh" "$@"; }
work=/var/tmp/pve-npiv-lab
log=$work/out
A=901 B=902 C=903
# In the notes of the VMs.  The script does not touch VMs without this.
mark='pve-npiv lab test'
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
# without PATTERN COMMAND...: the command works, and its output has no such line
without() {
    local pattern=$1 text
    shift
    text=$("$@") || return
    echo "$text"
    ! grep -q -e "$pattern" <<< "$text"
}
result() {
    echo "1..$count"
    [ $failed -eq 0 ] || { echo "# $failed of $count tests failed"; exit 1; }
}
# The same as check, but the test ends here if it fails
must() {
    local before=$failed
    check "$@"
    [ $failed -eq "$before" ] && return
    echo "# cannot go on without this"
    clean
    result
}
exists() { ls /etc/pve/nodes/*/{qemu-server,lxc}/"$1".conf 2> /dev/null; }
ours() { grep -qx "#$mark" /etc/pve/qemu-server/"$1".conf 2> /dev/null; }
# Delete the VMs of this test
clean() {
    local vm
    for vm in $A $B $C; do
        ours $vm || continue
        qm stop $vm
        [ ! -e /etc/pve/pve-npiv/$vm.conf ] || pve-npiv remove $vm
        qm destroy $vm
    done > $log 2>&1
}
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
# sizes of the disks in the guest in MiB, the smallest first
disks() { guest "$1" "lsblk -dbno TYPE,SIZE | awk '\$1 == \"disk\" {print \$2 / 1048576}' | sort -n | xargs"; }
is() { echo "$1"; [ "${1% }" = "$2" ]; }
lun_count() { pve-npiv luns "$1" | grep -c '^[0-9]'; }
# both_paths VMID NUMBER: it has this many LUNs, all with two paths that work
both_paths() {
    pve-npiv luns "$1" > $work/luns
    cat $work/luns
    awk -v want="$2" '/^[0-9]/ {n++; good += / 2 of 2 /} END {exit !(n > 0 && n == want && n == good)}' $work/luns
}
# links PATTERN: all disks, partitions and multipath devices of the VMs have a
# link in by-npiv, and no others in /dev/disk.  The filter for LVM relies on it.
links() {
    local dev name all=
    for dev in /sys/class/block/*; do
        readlink -f "$dev" | grep -q "/vport-.*/rport-" || grep -qs "^mpath-npiv-" "$dev/dm/uuid" || continue
        for name in $(udevadm info -q symlink "$dev" | tr ' ' '\n' | grep "^disk/" || echo none); do
            echo "${dev##*/} $name"
            [ "${name#disk/by-npiv/}" != "$name" ] || return
            all="$all $name"
        done
    done
    grep -q "$1" <<< "$all"
}
# detach_later LUN BYTES: Proxmox VE cannot remove it from the running VM
detach_later() {
    qm set $A --hotplug network,usb > /dev/null
    check "detach of LUN $1 without hotplug is an error" refused "uses scsi3 until you stop it" pve-npiv detach $A "$1"
    check "the guest still has LUN $1" guest $A "lsblk -dbno SIZE | grep -x ' *$2'"
    qm set $A --delete hotplug > /dev/null
}

setup() {
    [ -e /sys/class/net/fc0 ] || san up
    clean
    san switch a zone default permit > /dev/null
    san switch a zone delete lab$A > /dev/null 2>&1
    san switch a zone delete lab$B > /dev/null 2>&1
    cp --sparse=always "$image" $work/boot-a.raw
    cp --sparse=always "$image" $work/boot-b.raw
    truncate -s 200M $work/grow.raw
    san disk boot-a $work/boot-a.raw
    san disk boot-b $work/boot-b.raw
    san disk data-a 256
    san disk data-b 128
    san disk vg 64
    san disk shared 32
    san disk other 32
    san disk raid 48
    san disk pool 96
    san disk plain 40 -
    san disk grow $work/grow.raw
    local vm
    for vm in $A $B; do
        must "create VM $vm" qm create $vm --name lab$vm --memory 512 --agent 1 --scsihw virtio-scsi-single \
            --ostype l26 --serial0 socket --vga serial0 --description "$mark"
        # shellcheck disable=SC2086
        must "add ports to VM $vm" pve-npiv add $vm $via
    done
    check "attach without LUNs is refused" refused "does not show any LUN" pve-npiv attach $A
    map $A 0 boot-a
    map $A 1 data-a
    map $A 2 vg
    map $B 0 boot-b
    map $B 1 data-b
    pve-npiv rescan $A > /dev/null
    udevadm settle
    check "the disks and partitions of VM $A only have links in by-npiv" links "_part1"
    must "attach all LUNs" pve-npiv attach $A
    must "attach LUNs by number" pve-npiv attach $B 0 1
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
    check "VM $A sees its LUNs and no others" is "$(disks $A)" "64 256 $size"
    check "VM $B sees its LUNs and no others" is "$(disks $B)" "128 $size"
    check "both VMs use the same port of the host" is "$(cat /sys/class/fc_vports/*/symbolic_name)" "$(
        printf 'VM %s port%s on %s\n' $A 0 "$(hostname)" $B 0 "$(hostname)" $A 1 "$(hostname)" $B 1 "$(hostname)")"
    check "the multipath devices only have links in by-npiv" links "by-npiv/$(wwn $A wwnn)-"
    check "the port of the host does not see the LUNs" without "/host[0-9]*/rport-" sh -c \
        "readlink -f /sys/block/sd* | sed 's!/vport-.*!!'"
}

no_links() {
    ! find /dev/disk -type l -not -path "*/by-npiv/*" -printf "%p %l\n" | grep -w "sd[a-z]*[0-9]*\|dm-[0-9]*"
}
# host_disk LUN: a multipath device for a LUN of VM A that is not attached
host_disk() {
    local id
    id=$(pve-npiv luns $A | awk -v lun="$1" '$1 == lun {print $4}')
    multipathd add map "npiv-$(wwn $A wwnn)-$id" > /dev/null
    sleep 1
    echo "$d/$(wwn $A wwnn)-$id"
}
# The host does not touch the contents of the LUNs
host() {
    local vg id raid pool
    id=$(qm config $A | sed -n 's!^scsi2: \([^,]*\),.*!\1!p')
    qm shutdown $A > /dev/null
    map $A 3 raid
    map $A 4 pool
    pve-npiv login $A > /dev/null
    multipathd add map "npiv-${id##*/}" > /dev/null
    sleep 1
    vg='devices { global_filter = [ "a|.*|" ] }'
    # From an earlier run
    vgremove --config "$vg" -qff labvg > $log 2>&1
    vgcreate --config "$vg" labvg "$id" > /dev/null
    lvcreate --config "$vg" -an -Zn -n lv -l 100%FREE labvg > /dev/null
    check "the volume group of the VM can be found without the filter" vgs --config "$vg" labvg
    check "the host does not see the volume group of the VM" not vgs labvg
    check "the host does not see its disk" without npiv pvs -a

    # RAID and ZFS, with signatures on LUNs that are not attached
    raid=$(host_disk 3) pool=$(host_disk 4)
    if command -v mdadm > /dev/null; then
        mdadm --create /dev/md/lab --run --level=1 --raid-devices=2 --metadata=1.2 "$raid" missing > $log 2>&1
        mdadm --stop /dev/md/lab > $log 2>&1
        check "there is a RAID on a LUN" mdadm --examine "$raid"
    fi
    truncate -s 96M $work/pool.raw
    zpool create -f labpool $work/pool.raw
    zpool export labpool
    dd if=$work/pool.raw of="$pool" bs=1M oflag=direct status=none
    check "there is a ZFS pool on a LUN" zdb -l "$pool"
    pve-npiv logout $A
    pve-npiv login $A > /dev/null
    raid=$(host_disk 3) pool=$(host_disk 4)
    sleep 3
    if command -v mdadm > /dev/null; then
        check "the host does not start the RAID" without "^md" cat /proc/mdstat
    fi
    check "the host does not import the pool" not zpool list labpool
    # What Proxmox VE does if a storage of the type "zfspool" is not there
    zpool import -d /dev/disk/by-id -a -o cachefile=none > $log 2>&1
    check "a storage of the type zfspool does not import it either" not zpool list labpool
    check "no other links to these LUNs" no_links
    pve-npiv logout $A
    multipath -w "npiv-${raid##*/}" > /dev/null
    multipath -w "npiv-${pool##*/}" > /dev/null
    unmap $A 3
    unmap $A 4
    check "start VM $A" qm start $A
    check "VM $A is up" up $A
    udevadm settle
    vgchange -ay > /dev/null 2>&1
    check "the volume of the VM is not active on the host" not ls /dev/mapper/labvg-lv
    check "no other links to the disks of the VMs" no_links
    check "no partitions of multipath devices" without "-part" dmsetup ls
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
# The Fibre Channel target of Linux, our storage system, can hang if a link goes
# down while it waits for the data of a write.  So pause the VMs for this moment:
# QEMU finishes their writes first.  The next commands still go to the path that
# is gone.
link_down() {
    local vm
    for vm in $A $B; do qm suspend $vm; done
    link "$1" disable
    for vm in $A $B; do qm resume $vm; done
}
paths() {
    local luns
    luns=$(lun_count $A)
    guest $A "echo '$(echo "$load" | base64 -w 0)' | base64 -d > /run/load.sh; dmesg -C
        systemd-run -q --unit load bash /run/load.sh"
    sleep 3
    link_down a
    sleep 12
    check "fabric a is down" sh -c "pve-npiv luns $A | grep '1 of 2'"
    link a enable
    sleep 12
    check "fabric a is back" both_paths $A "$luns"
    check "restart multipathd" systemctl restart multipathd
    sleep 5
    check "all paths are there after that" both_paths $A "$luns"
    link_down b
    sleep 12
    link_down a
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
    detach_later 5 33554432
    check "detach the LUN from VM $A" pve-npiv detach $A 5
    check "detach the LUN from VM $B" pve-npiv detach $B 5
    unmap $A 5
    unmap $B 5
}

# The storage system shows another LUN with the number of an attached one
identity() {
    map $A 5 shared
    check "attach a LUN with one path" pve-npiv attach $A --reservations 5
    unmap $A 5
    map $A 5 other
    check "rescan notices another LUN in its place" refused "scsi3: .* the storage system shows" pve-npiv rescan $A
    check "the VM still runs" qm agent $A ping
    qm shutdown $A > /dev/null
    check "the start with another LUN is refused" refused "scsi3: .* the storage system shows" qm start $A
    check "the ports are logged out after that" not vports $A
    check "attach is refused, too" refused "scsi3: .* the storage system shows" pve-npiv attach $A
    check "detach the old LUN" pve-npiv detach $A scsi3
    check "attach the new one" pve-npiv attach $A --reservations 5
    check "start VM $A" qm start $A
    check "VM $A is up" up $A
    check "detach the LUN" pve-npiv detach $A 5
    unmap $A 5

    map $A 6 plain
    check "a LUN without a WWID is refused" refused "does not report a WWID for LUN 6" pve-npiv attach $A 6
    check "it is ignored if all LUNs are attached" pve-npiv attach $A
    check "it is not in the configuration" without "lun-6\|_none" cat /etc/pve/qemu-server/$A.conf
    unmap $A 6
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
    detach_later 7 $((300 << 20))
    check "detach it from the running VM" pve-npiv detach $A 7
    sleep 1
    check "the guest does not see it any more" guest $A "! lsblk -dbno SIZE | grep -x ' *$((300 << 20))'"
    unmap $A 7
    check "the host does not see it any more" without "^7 " pve-npiv rescan $A
}

lifecycle() {
    local disk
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
    check "a start without one of the LUNs is refused" refused "scsi1: .*: missing" \
        env PVE_NPIV_TIME_SCALE=0.2 qm start $A
    check "the ports are logged out after that" not vports $A
    map $A 1 data-a
    check "start with leftovers" sh -c "pve-npiv login $A && qm start $A"

    # Something on the host uses the disk when the VM stops
    disk=$(qm config $A | sed -n 's!^scsi1: \([^,]*\),.*!\1!p')
    echo "0 2048 linear $disk 0" | dmsetup create labhold
    qm stop $A > $log 2>&1
    sleep 1
    check "the ports stay while the host uses a disk" vports $A
    check "the next start is refused" refused "still in use on this host" qm start $A
    dmsetup remove labhold
    check "start when it is free" qm start $A
}

copies() {
    local disk
    disk=$(qm config $B | sed -n 's/^scsi1: //p')
    check "clone is refused" refused "" qm clone $B $C
    rm -f $work/vzdump-qemu-*
    must "backup" vzdump $B --dumpdir $work --mode snapshot
    must "restore as another VM" qmrestore $work/vzdump-qemu-$B-*.vma $C
    check "the copy has no LUNs" without "^scsi.*npiv" cat /etc/pve/qemu-server/$C.conf
    qm set $C --scsi1 "$disk" > /dev/null
    check "it does not start with a LUN of VM $B" refused "not the Fibre Channel port" qm start $C
    sed 's/^#.*//' /etc/pve/pve-npiv/$B.conf > /etc/pve/pve-npiv/$C.conf
    check "it does not start with the port names of VM $B" refused "belongs to VM $B, too" qm start $C
    rm /etc/pve/pve-npiv/$C.conf
    check "VM $B still runs" guest $B "touch /root/x && sync"
    qm destroy $C
}

# VM B is lost, and the host does not know its LUNs.  Restore it from the backup.
lost() {
    qm stop $B
    qm destroy $B
    sed -i "/npiv-$(wwn $B wwnn)/d" /etc/multipath/wwids
    must "restore VM $B" qmrestore $work/vzdump-qemu-$B-*.vma $B
    check "the disks are not in the configuration" without "^scsi[0-9]" cat /etc/pve/qemu-server/$B.conf
}
# The disks of VM B, without the port names
disks_of() { sed -n 's/by-npiv\/\(path\/\)\{0,1\}[^,]*-naa/\1naa/; /^scsi[0-9]\|^boot/p' /etc/pve/qemu-server/$B.conf; }
restore() {
    local disk before
    map $B 5 shared
    map $B 6 other
    check "attach a LUN with reservations to VM $B" pve-npiv attach $B --reservations 5
    qm shutdown $B > /dev/null
    pve-npiv login $B > /dev/null
    disk=$(qm config $B | sed -n 's/^scsi0: //p')
    qm set $B --delete scsi0 > /dev/null
    qm set $B --scsi4 "$disk,discard=on" --boot order=scsi4 > /dev/null
    before=$(disks_of)
    rm -f $work/vzdump-qemu-*
    must "backup" vzdump $B --dumpdir $work

    lost
    check "restore the disks" pve-npiv restore $B
    check "they are the same as before" is "$(disks_of)" "$before"
    check "start VM $B" qm start $B
    check "VM $B is up" up $B

    lost
    rm /etc/pve/pve-npiv/$B.conf
    # shellcheck disable=SC2086
    must "add new ports" pve-npiv add $B $via
    san switch a zone add lab$B "$(wwn $B port0)"
    map $B 0 boot-b
    map $B 1 data-b
    check "restore without one of the LUNs is refused" refused "scsi2: .*does not show this LUN" pve-npiv restore $B
    check "nothing has changed" without "^scsi[0-9]" cat /etc/pve/qemu-server/$B.conf
    map $B 5 shared
    check "restore the disks with new port names" pve-npiv restore $B
    check "they are the same as before" is "$(disks_of)" "$before"
    check "the notes are the same as before" is "$(grep '^#' /etc/pve/qemu-server/$B.conf)" "#$mark"
    check "start VM $B" qm start $B
    check "VM $B is up" up $B
    check "detach the LUN" pve-npiv detach $B 5
    unmap $B 5
}

# lun_0 PORTNAME: the directory of LUN 0 behind a virtual port in sysfs
lun_0() { ls -d "$(dirname "$(grep -l "$1" /sys/class/fc_vports/*/port_name)")"/device/host*/rport-*/target*/*:0; }
# Virtual ports from somebody else on the same adapter
others() {
    local host other name=2001020000000099 node=2000020000000099 port lun
    host=$(dirname "$(grep -l 0x200002fc00000002 /sys/class/fc_host/*/port_name)")
    port=$(wwn $A port1)
    san map b $name 0 other
    echo $name:$node > "$host/vport_create"
    sleep 5
    udevadm settle
    lun=$(lun_0 $name)
    check "another virtual port sees its LUN" sh -c "ls '$lun/block' | grep sd"
    check "its disk has no name for a VM" without $name ls $d/path
    if [ ! -e /etc/udev/rules.d/59-vfc-npiv.rules ]; then
        check "its disk has its normal links" not no_links
    fi

    # In the wrong fabric, where it does not see the LUNs of the VM.  The host
    # would use them like its own, because the port is not from pve-npiv.
    other=$(dirname "$(grep -l 0x200002fc00000000 /sys/class/fc_host/*/port_name)")
    qm shutdown $A > /dev/null
    echo "$port:$(wwn $A wwnn)" > "$other/vport_create"
    sleep 1
    check "login with a port from somebody else is refused" refused "has not created it" pve-npiv login $A
    check "logout is refused, too" refused "has not created it" pve-npiv logout $A
    check "the port is still there" grep "$port" /sys/class/fc_vports/*/port_name
    echo "$port:$(wwn $A wwnn)" > "$other/vport_delete"
    echo $name:$node > "$host/vport_delete"

    # A host that does not probe new SCSI devices by itself
    echo 0 > /sys/bus/scsi/drivers_autoprobe
    echo $name:$node > "$host/vport_create"
    sleep 5
    lun=$(lun_0 $name)
    check "the other port sees its LUN without automatic probing" cat "$lun/wwid"
    check "this LUN has no disk" not ls "$lun/block"
    check "VM $A starts" qm start $A
    check "VM $A is up" up $A
    check "its LUNs have all paths" sh -c "pve-npiv luns $A | grep -c '2 of 2' | grep 3"
    echo 1 > /sys/bus/scsi/drivers_autoprobe
    echo $name:$node > "$host/vport_delete"
    san unmap b $name 0
}

remove() {
    local vm
    check "remove is refused while the VM runs" refused "is running" pve-npiv remove $B
    for vm in $A $B; do
        qm stop $vm
        check "remove the ports of VM $vm" pve-npiv remove $vm
        check "no disks are left in VM $vm" without "by-npiv\|^hookscript" cat /etc/pve/qemu-server/$vm.conf
        qm destroy $vm
    done
    check "no virtual ports are left" not ls /sys/class/fc_vports/*/port_name
    check "no links are left" [ -z "$(find $d -type l 2> /dev/null)" ]
    check "no multipath devices are left" without npiv dmsetup ls
    check "multipathd has forgotten the disks" without "^/npiv" cat /etc/multipath/wwids
    check "no configuration is left" not ls /etc/pve/pve-npiv/*.conf
}

if [ $# -lt 1 ] || [ ! -f "$1" ]; then
    sed -n '2,/^# Copyright/{/Copyright/!s/^# \{0,1\}//p}' "$0" 
    exit 2
fi
image=$1
shift
mkdir -p $work
[ $# -gt 0 ] || set -- setup zoning boot host paths reservations identity change lifecycle copies restore others remove
for vm in $A $B $C; do
    if [ -n "$(exists $vm)" ] && ! ours $vm; then
        echo "$vm exists and is not from this test. It needs the numbers $A, $B and $C and deletes them" >&2
        exit 2
    fi
done
for stage in "$@"; do
    echo "# $stage"
    if [ "$stage" != setup ] && { ! ours $A || ! ours $B; }; then
        echo "the VMs $A and $B are missing, start with the stage 'setup'" >&2
        exit 2
    fi
    $stage
done
result
