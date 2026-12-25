#!/bin/sh
# Tests of pve-npiv without privileges, Fibre Channel or Proxmox VE: sysfs,
# the configuration and "qm" are replaced by files in a temporary directory.
#
# Copyright (c) 2026 Moritz Mantel
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u

here=$(cd "$(dirname "$0")" && pwd)
tool=$here/../pve-npiv
PVE_NPIV_ROOT=$(mktemp -d)
R=$PVE_NPIV_ROOT
export PVE_NPIV_ROOT PVE_NPIV_TIME_SCALE=0.1
export PATH="$R/bin:$PATH"
fifos='' failed=0 count=0
cleanup() {
    for fifo in $fifos; do echo quit > "$fifo"; done
    wait
    rm -rf "$R"
}
trap cleanup EXIT

ok() { count=$((count + 1)); echo "ok $count - $1"; }
bad() { count=$((count + 1)); failed=$((failed + 1)); echo "not ok $count - $1"; sed 's/^/#   /' "$R/out"; }
# is TEXT COMMAND...: the command succeeds
is() { t=$1; shift; if "$@" > "$R/out" 2>&1; then ok "$t"; else bad "$t"; fi; }
# fails TEXT PATTERN COMMAND...: the command fails with this message
fails() {
    t=$1 p=$2
    shift 2
    if "$@" > "$R/out" 2>&1; then bad "$t (no error)"; return; fi
    if grep -q -- "$p" "$R/out"; then ok "$t"; else bad "$t"; fi
}
# has TEXT FILE PATTERN: the file has a line like this
has() { cp "$2" "$R/out" 2>/dev/null; if grep -q -e "$3" "$2"; then ok "$1"; else bad "$1"; fi; }

put() { mkdir -p "$(dirname "$R/$1")"; echo "$2" > "$R/$1"; }

fabric_a=1000000000000001 fabric_b=1000000000000002
storage=5000000000000001

# phys NUMBER WWPN FABRIC: a port of the host
phys() {
    d=sys/class/fc_host/host$1
    put $d/port_name "0x$2"
    put $d/port_state Online
    put $d/speed "16 Gbit"
    put $d/fabric_name "0x$3"
    put $d/npiv_vports_inuse 0
    put $d/max_npiv_vports 255
    mkfifo "$R/$d/vport_create" "$R/$d/vport_delete"
    fifos="$fifos $R/$d/vport_create $R/$d/vport_delete"
    kernel_create "$1" &
    kernel_delete "$1" &
}

# What the kernel does: the virtual port N gets the SCSI host 10N and sees the
# LUNs that are listed in luns.N as "LUN WWID"
kernel_create() {
    while req=$(cat "$R/sys/class/fc_host/host$1/vport_create") && [ "$req" != quit ]; do
        wwpn=${req%:*} v=sys/class/fc_vports/vport-$1:0-0 h=10$1
        put sys/class/fc_host/host$h/port_name "0x$wwpn"
        r=sys/class/fc_remote_ports/rport-$h:0-1
        put $r/port_name "0x$storage"
        put $r/roles "FCP Target"
        put $r/port_state Online
        while read -r lun wwid; do
            s=$r/device/target$h:0:0/$h:0:0:$lun
            put "$s/type" 0
            put "$s/wwid" "$wwid"
            put "$s/state" running
            put "$s/block/sd$1$lun/size" 2097152
            put "$s/vendor" ACME
            put "$s/model" DISK
            put "dev/disk/by-npiv/path/$wwpn-$storage-lun-$lun" disk
        done < "$R/luns.$1"
        mkdir -p "$R/$v/device/host$h"
        put $v/node_name "0x${req#*:}"
        put $v/vport_state Active
        put $v/port_name "0x$wwpn"
    done
}
kernel_delete() {
    while req=$(cat "$R/sys/class/fc_host/host$1/vport_delete") && [ "$req" != quit ]; do
        rm -rf "$R/sys/class/fc_host/host10$1" "$R/dev/disk/by-npiv/path/${req%:*}"-* \
            "$R/sys/class/fc_remote_ports/rport-10$1:0-1"
        rm -rf "$R/sys/class/fc_vports/vport-$1:0-0"
    done
}

vports() { ls "$R/sys/class/fc_vports" 2>/dev/null | wc -l; }
no_vports() { [ "$(vports)" -eq 0 ]; }
two_vports() { [ "$(vports)" -eq 2 ]; }
no_maps() { ! ls "$R"/sys/block/dm-*; }
lacks() { ! grep -e "$1" "$2"; }
start() { "$tool" "$1" pre-start; }
stop() { "$tool" "$1" post-stop; }

mkdir -p "$R/bin"
cat > "$R/bin/qm" <<'EOF'
#!/bin/sh
echo "$*" >> "$PVE_NPIV_ROOT/qm.log"
EOF
cat > "$R/bin/multipathd" <<'EOF2'
#!/bin/sh
name=${3#npiv-} dm=$PVE_NPIV_ROOT/sys/block/dm-${3##*.} link=$PVE_NPIV_ROOT/dev/disk/by-npiv/${3#npiv-}
case $1 in
add)
    mkdir -p "$dm/dm"
    echo "mpath-$3" > "$dm/dm/uuid"
    echo "$3" > "$dm/dm/name"
    echo disk > "$link"
    ;;
remove)
    [ -e "$PVE_NPIV_ROOT/busy" ] || rm -rf "$dm" "$link"
    ;;
esac
echo ok
EOF2
cat > "$R/bin/multipath" <<'EOF2'
#!/bin/sh
echo "$*" >> "$PVE_NPIV_ROOT/multipath.log"
EOF2
chmod 755 "$R"/bin/*
put proc/sys/kernel/hostname pve1
put etc/pve/.members '{"nodelist":{"pve1":{"online":1,"ip":"192.0.2.1"},"pve2":{"online":0,"ip":"192.0.2.2"}}}'
vmdir=etc/pve/nodes/pve1/qemu-server
mkdir -p "$R/$vmdir"
ln -s nodes/pve1/qemu-server "$R/etc/pve/qemu-server"
put $vmdir/100.conf "scsihw: virtio-scsi-single"
put $vmdir/101.conf "scsihw: virtio-scsi-single"
put etc/pve/nodes/pve2/qemu-server/102.conf "name: other"
printf '1 naa.a\n2 naa.b\n' > "$R/luns.1"
printf '1 naa.a\n2 naa.b\n' > "$R/luns.2"
phys 1 2100000000000001 $fabric_a
phys 2 2100000000000002 $fabric_b
conf=$R/etc/pve/pve-npiv

fails "no command" "^usage" "$tool"
fails "unknown command" "^usage" "$tool" frobnicate
fails "VMID is not a number" "^usage" "$tool" login foo
is "ports" "$tool" ports
has "ports shows the fabric" "$R/out" "host1.*10:00:00:00:00:00:00:01.*0 of 255"

fails "add for a VM that does not exist" "no VM 999" "$tool" add 999
fails "add for a VM on another node" "on node pve2" "$tool" add 102
fails "add with a wrong port" "host7 is not" "$tool" add 100 --via host7
is "add" "$tool" add 100
has "one port for each fabric" "$conf/100.conf" "^port1: 20:02:02:.* 10:00:00:00:00:00:00:02$"
has "the hookscript is set" "$R/qm.log" "^set 100 --hookscript local:snippets/pve-npiv$"
fails "add again" "already has" "$tool" add 100
is "add with one port" "$tool" add 101 --via host1
has "the port name of the host is stored" "$conf/101.conf" "^port0: .* 21:00:00:00:00:00:00:01$"

is "login" "$tool" login 100
is "two virtual ports" two_vports
has "the node is stored" "$conf/100.conf" "^node: pve1$"
is "luns" "$tool" luns 100
has "luns shows the disk with two paths" "$R/out" "^1  *1 GiB *naa.a *ACME DISK *2 of 2 *-$"
is "no multipath device for a LUN that is not attached" [ ! -e "$R/sys/block/dm-a" ]
wwnn=$(sed -n 's/^wwnn: //p' "$conf/100.conf" | tr -d :)
p0=$(sed -n 's/^port0: \([^ ]*\) .*/\1/p' "$conf/100.conf" | tr -d :)
d=/dev/disk/by-npiv
# qm_was TEXT: the last call of qm
qm_was() { tail -n 1 "$R/qm.log"; [ "$(tail -n 1 "$R/qm.log")" = "$1" ]; }
fails "attach with a wrong LUN" "no LUN 7" "$tool" attach 100 7
is "attach" "$tool" attach 100
is "attach adds one disk for each LUN" \
    qm_was "set 100 --scsi0 $d/$wwnn-naa.a,backup=0,shared=1 --scsi1 $d/$wwnn-naa.b,backup=0,shared=1"
is "attach with reservations" "$tool" attach 100 --reservations naa.b
is "this disk has one path" qm_was "set 100 --scsi0 $d/path/$p0-$storage-lun-2,backup=0,scsiblock=1,shared=1"
is "logout" "$tool" logout 100
is "no virtual port is left" no_vports
is "no multipath device is left" no_maps
is "the node is removed" lacks "^node" "$conf/100.conf"

disks="scsihw: virtio-scsi-single
scsi0: $d/$wwnn-naa.a,backup=0,shared=1
scsi3: $d/path/$p0-$storage-lun-2,backup=0,scsiblock=1,shared=1"
put $vmdir/100.conf "$disks"
is "start" start 100
is "the start logs in" two_vports
is "the start makes the multipath device" [ -e "$R/sys/block/dm-a" ]
is "start with ports that are left over" start 100
is "luns" "$tool" luns 100
has "luns shows the disks of the VM" "$R/out" "2 of 2 *scsi0$"
has "luns shows a disk with one path" "$R/out" "2 of 2 *scsi3 (one path)$"
is "attach again" "$tool" attach 100
has "nothing is left to attach" "$R/out" "attached already"
is "detach by number" "$tool" detach 100 1
is "detach removes the disk" qm_was "set 100 --delete scsi0"
has "multipathd forgets the disk" "$R/multipath.log" "^-w npiv-$wwnn-naa.a$"
is "detach by the disk in the VM" "$tool" detach 100 scsi3
is "detach removes the disk" qm_was "set 100 --delete scsi3"
fails "detach of a disk that is not attached" "no LUN scsi2" "$tool" detach 100 scsi2

is "start" start 100
put run/qemu-server/100.pid 4711
mkdir -p "$R/proc/4711"
echo /usr/bin/kvm -id 100 -name x | tr ' ' '\0' > "$R/proc/4711/cmdline"
is "stop hook while the VM runs" stop 100
is "the ports of a running VM stay" two_vports
fails "logout while the VM runs" "is running" "$tool" logout 100
fails "remove while the VM runs" "is running" "$tool" remove 100
echo /usr/bin/kvm -id 1001 -name x | tr ' ' '\0' > "$R/proc/4711/cmdline"
touch "$R/busy"
fails "logout while the host uses the disk" "still in use on this host" "$tool" logout 100
is "the ports stay if the host uses the disk" two_vports
rm "$R/busy"
is "stop" stop 100
is "the stop logs out" no_vports
is "unknown phase" "$tool" 100 some-phase

fails "live migration" "live migration is not possible" env PVE_MIGRATED_FROM=pve2 "$tool" 100 pre-start
is "no login for the live migration" no_vports
put $vmdir/104.conf "hookscript: local:snippets/pve-npiv"
is "live migration of a VM without ports" env PVE_MIGRATED_FROM=pve2 "$tool" 104 pre-start

# one fabric has a problem
printf '1 naa.a\n' > "$R/luns.2"
is "start with one path" start 100
is "stop" stop 100
put sys/class/fc_host/host2/port_state Linkdown
is "start with one link down" start 100
has "it says which port is down" "$R/out" "port1: host2 is Linkdown"
is "stop" stop 100
put sys/class/fc_host/host2/port_state Online

echo "9 naa.z" > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"
fails "start without LUNs" "^  naa.a$" start 100
is "a failed start logs out" no_vports
is "luns while the VM is stopped" "$tool" luns 100
has "luns shows what is missing" "$R/out" "naa.a *- *missing *scsi0$"
printf '1 naa.a\n2 naa.b\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"

# the node that had the ports is offline
echo "node: pve2" >> "$conf/100.conf"
is "start after a failure of the other node" start 100
has "the node has changed" "$conf/100.conf" "^node: pve1$"
is "stop" stop 100

# a restored copy, and a copied configuration
put $vmdir/103.conf "scsi0: $d/$wwnn-naa.a,backup=0,shared=1"
fails "start of a copy" "but not the Fibre Channel port" start 103
put $vmdir/103.conf "scsi0: $d/path/$p0-$storage-lun-1,backup=0,scsiblock=1,shared=1"
fails "start of a copy, one path" "but not the Fibre Channel port" start 103
is "login of the original" "$tool" login 100
sed 's/^#.*//' "$conf/100.conf" > "$conf/103.conf"
fails "two VMs with the same port name" "belongs to VM 1.., too" start 103
fails "logout of the copy" "belongs to VM 1.., too" "$tool" logout 103
fails "remove for the copy" "belongs to VM 1.., too" "$tool" remove 103
is "the ports of the original stay" two_vports
fails "the original, too" "belongs to VM 1.., too" start 100
put $vmdir/103.conf "scsi0: $d/$wwnn-naa.a,backup=0,shared=1"
sed -i 's/^\(port.: 20:0.\):02/\1:03/' "$conf/103.conf"
fails "two VMs with the same node name" "belongs to VM 1.., too" start 103
rm "$conf/103.conf"
is "logout of the original" "$tool" logout 100
is "no virtual port is left" no_vports

is "remove" "$tool" remove 100
has "remove deletes the disks" "$R/qm.log" "^set 100 --delete scsi0,scsi3$"
is "the configuration is removed" [ ! -e "$conf/100.conf" ]

# LVM
lvm=$R/etc/lvm/lvm.conf
mkdir -p "$R/etc/lvm"
ours='^[^#]*"r|^/dev/disk/by-npiv/|"'
filter() {
    printf '%b' "$2" > "$lvm"
    cp "$lvm" "$R/lvm.old"
    is "LVM filter, $1" "$tool" lvm-filter on
    has "the filter is there, $1" "$lvm" "$ours"
    cp "$lvm" "$R/lvm.new"
    "$tool" lvm-filter on > /dev/null 2>&1
    is "it is not added twice, $1" cmp "$lvm" "$R/lvm.new"
    "$tool" lvm-filter off
    is "it is removed, $1" cmp "$lvm" "$R/lvm.old"
}
filter "no filter" 'devices {\n\t# global_filter = [ "a|.*|" ]\n}\n'
filter "filter of Proxmox VE" 'devices {\n}\ndevices {\n     # added\n     global_filter=["r|/dev/zd.*|","r|/dev/rbd.*|"]\n}\n'
filter "filter over several lines" 'devices {\n\tglobal_filter = [\n\t\t"r|/dev/zd.*|"\n\t]\n}\n'

# names in /dev
put sys/class/fc_host/host7/node_name 0x2000020000000001
put sys/class/fc_host/host7/port_name 0x2001020000000001
put sys/class/fc_remote_ports/rport-7:0-1/port_name 0x5000000000000001
dev=/devices/pci0000:00/0000:05:00.0/host5/vport-5:0-0/host7/rport-7:0-1/target7:0:1/7:0:1:3
n=2000020000000001 p=2001020000000001-5000000000000001-lun-3
# id TEXT ARGUMENT RESULT
id_is() { "$here/../udev/pve-npiv-id" "$2" > "$R/out"; is_same "$1" "$3"; }
is_same() { if [ "$(cat "$R/out")" = "$2" ]; then ok "$1"; else bad "$1"; fi; }
id_is "name of a disk without a WWID" $dev/block/sdb "$n-$p $p"
put $dev/wwid "naa.6001405000000001"
mkdir -p "$R/sys$dev"
cp "$R$dev/wwid" "$R/sys$dev/wwid"
id_is "name of a disk" $dev/block/sdb "$n-naa.6001405000000001 $p"
id_is "name of a partition" $dev/block/sdb/sdb12 "$n-naa.6001405000000001-part12 $p-part12"
echo "t10.ACME    DISK, 1" > "$R/sys$dev/wwid"
id_is "name of a disk with an unusual WWID" $dev/block/sdb "$n-t10.ACME_DISK_1 $p"
id_is "name of a multipath device" mpath-npiv-$n-naa.6001405000000001 "$n-naa.6001405000000001"
if udevadm verify --help > /dev/null 2>&1; then
    is "udev rule" udevadm verify --resolve-names=never "$here/../udev/57-pve-npiv.rules"
fi

echo "1..$count"
[ $failed -eq 0 ] || { echo "# $failed of $count tests failed"; exit 1; }
