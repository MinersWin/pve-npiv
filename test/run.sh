#!/bin/sh
# Tests of pve-npiv without privileges, Fibre Channel or Proxmox VE: sysfs,
# the configuration and "qm" are replaced by files in a temporary directory.
# This needs LVM (Debian: lvm2) to read its configuration.
#
# Copyright (c) 2026 Moritz Mantel
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u

here=$(cd "$(dirname "$0")" && pwd)
src=$here/..
tool=$src/pve-npiv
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
# hasnt TEXT FILE PATTERN: no line of the file is like this
hasnt() { cp "$2" "$R/out" 2>/dev/null; if [ -e "$2" ] && ! grep -q -e "$3" "$2"; then ok "$1"; else bad "$1"; fi; }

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

# What the kernel and udev do: the virtual port N gets the SCSI host 10N and sees
# the LUNs that are listed in luns.N as "LUN WWID"
kernel_create() {
    while req=$(cat "$R/sys/class/fc_host/host$1/vport_create") && [ "$req" != quit ]; do
        (
        flock 9
        wwpn=${req%:*} v=sys/class/fc_vports/vport-$1:0-0 h=10$1
        put sys/class/fc_host/host$h/port_name "0x$wwpn"
        put sys/class/fc_host/host$h/node_name "0x${req#*:}"
        mkdir -p "$R/new.$1/device/host$h" "$R/${v%/*}"
        put "new.$1/node_name" "0x${req#*:}"
        put "new.$1/port_name" "0x$wwpn"
        put "new.$1/vport_state" Initializing
        mv "$R/new.$1" "$R/$v"
        r=sys/class/fc_remote_ports/rport-$h:0-1
        put $r/port_name "0x$storage"
        put $r/roles "FCP Target"
        put $r/port_state "$(cat "$R/rport_state")"
        dev=/devices/pci0/host$1/vport-$1:0-0/host$h/rport-$h:0-1
        mkdir -p "$R/sys$dev"
        ln -s "$R/sys$dev" "$R/$r/device"
        while read -r lun wwid; do
            s=$dev/target$h:0:0/$h:0:0:$lun
            disk=sd$(echo "$1$lun" | tr 0-9 a-j)
            put "sys$s/type" 0
            [ -z "$wwid" ] || put "sys$s/wwid" "$wwid"
            put "sys$s/state" running
            put "sys$s/block/$disk/size" 2097152
            put "sys$s/vendor" ACME
            put "sys$s/model" DISK
            put "sys/block/$disk/queue/logical_block_size" "$(cat "$R/block_size")"
            put "dev/$disk" disk
            udev "$s/block/$disk"
        done < "$R/luns.$1"
        put $v/vport_state Active
        ) 9> "$R/lock.$1"
    done
}
kernel_delete() {
    while req=$(cat "$R/sys/class/fc_host/host$1/vport_delete") && [ "$req" != quit ]; do
        (
        flock 9
        rm -rf "$R/sys/class/fc_host/host10$1" "$R/dev/disk/by-npiv/path/${req%:*}"-* \
            "$R/sys/class/fc_remote_ports/rport-10$1:0-1" "$R/sys/devices/pci0/host$1" "$R/sys/block/sd$(echo "$1" | tr 0-9 a-j)"*
        rm -rf "$R/sys/class/fc_vports/vport-$1:0-0"
        ) 9> "$R/lock.$1"
    done
}
udev() {
    "$tool" udev-names "$1" > "$R/names.${1##*/}" 2> /dev/null || return
    read -r map path < "$R/names.${1##*/}"
    mkdir -p "$R/dev/disk/by-npiv/path"
    ln -sfn "../../../${1##*/}" "$R/dev/disk/by-npiv/$path"
    put "udev/${1##*/}" "$map"
}

vports() { ls "$R/sys/class/fc_vports" 2>/dev/null | wc -l; }
no_vports() { [ "$(vports)" -eq 0 ]; }
two_vports() { [ "$(vports)" -eq 2 ]; }
no_maps() { ! ls "$R"/sys/block/dm-*; }
not() { ! "$@"; }
lacks() { ! grep -e "$1" "$2"; }
start() { "$tool" "$1" pre-start; }
stop() { "$tool" "$1" post-stop; }

mkdir -p "$R/bin"
# Changes the configuration like Proxmox VE, and only the version that --digest
# is for
cat > "$R/bin/qm" <<'EOF'
#!/bin/sh
conf=$PVE_NPIV_ROOT/etc/pve/qemu-server/$2.conf log=
[ "$1" = set ] || exit 1
vmid=$2
shift 2
sleep 0.2
while [ $# -gt 0 ]; do
    case $1 in
    --digest)
        [ "$2" = "$(sha1sum < "$conf" | cut -d ' ' -f 1)" ] || { echo "detected modified configuration"; exit 1; }
        ;;
    --delete)
        log="$log $1 $2"
        if [ -e "$PVE_NPIV_ROOT/no_hotplug" ]; then
            printf '\n[PENDING]\ndelete: %s\n' "$2" >> "$conf"
            set -- "$1" ""
        fi
        for key in $(echo "$2" | tr , ' '); do
            [ "$key" = description ] && key='#.*' || key="$key:"
            sed -i "/^$key/d" "$conf"
        done
        ;;
    --description)
        log="$log $1"
        sed -i '/^#/d' "$conf"
        echo "$2" | sed 's/%/%25/g; s/:/%3A/g; s/^/#/' | cat - "$conf" > "$conf.new"
        mv "$conf.new" "$conf"
        ;;
    --*)
        log="$log $1 $2"
        sed -i "/^${1#--}:/d" "$conf"
        echo "${1#--}: $2" >> "$conf"
        ;;
    esac
    shift 2
done
echo "set $vmid$log" >> "$PVE_NPIV_ROOT/qm.log"
EOF
cat > "$R/bin/multipathd" <<'EOF2'
#!/bin/sh
cd "$PVE_NPIV_ROOT" || exit
name=${3#npiv-}
dm=dm-$(echo "$name" | cksum | cut -d ' ' -f 1) link=dev/disk/by-npiv/$name
case "$1 $2" in
"add map")
    disks=$(grep -lx -e "$name" udev/* | sed 's!.*/!!')
    [ -n "$disks" ] || { echo fail; exit; }
    # Somebody else changes the VM
    [ ! -e edit ] || echo "# edited" >> etc/pve/qemu-server/100.conf
    mkdir -p "sys/block/$dm/dm" "sys/block/$dm/slaves"
    echo disk > "dev/$dm"
    for disk in $disks $(cat extra_path 2> /dev/null); do
        [ ! -e "sys/block/$disk" ] || ln -sfn "../../$disk" "sys/block/$dm/slaves/$disk"
    done
    echo "mpath-$3" > "sys/block/$dm/dm/uuid"
    echo "$3" > "sys/block/$dm/dm/name"
    ln -sfn "../../$(cat wrong_link 2> /dev/null || echo "$dm")" "$link"
    ;;
"remove map")
    [ -e busy ] || rm -rf "sys/block/$dm" "$link"
    # Now it is done with another disk
    if [ -e late_map ] && [ "$3" != "$(cat late_map)" ]; then
        map=$(cat late_map)
        rm late_map
        "$0" add map "$map"
    fi
    ;;
"show maps")
    for uuid in sys/block/dm-*/dm/uuid; do
        [ -e "$uuid" ] || exit
        n=$(ls "${uuid%/dm/uuid}/slaves" | wc -l)
        [ ! -e no_active_path ] || n=0
        echo "$(sed 's/^mpath-//' "$uuid") $n"
    done
    exit
    ;;
esac
echo ok
EOF2
cat > "$R/bin/multipath" <<'EOF2'
#!/bin/sh
echo "$*" >> "$PVE_NPIV_ROOT/multipath.log"
EOF2
# The real one, with the configuration in the temporary directory.  Without root,
# it would show a warning.
cat > "$R/bin/lvmconfig" <<'EOF2'
#!/bin/sh
err=$(mktemp "$PVE_NPIV_ROOT/lvm.XXXXXX")
LVM_SYSTEM_DIR=$PVE_NPIV_ROOT/etc/lvm PATH=$PATH:/usr/sbin:/sbin lvm lvmconfig "$@" 2> "$err"
code=$?
grep -v "non-root user" "$err" >&2
rm "$err"
exit $code
EOF2
chmod 755 "$R"/bin/*
put proc/sys/kernel/hostname pve1
put rport_state Online
put block_size 512
mkdir -p "$R/udev"
printf 'devices {\n}\n' | { mkdir -p "$R/etc/lvm"; cat > "$R/etc/lvm/lvm.conf"; }
rule=usr/lib/udev/rules.d/57-pve-npiv.rules
put $rule rule
members() { put etc/pve/.members "{\"nodelist\":{\"pve1\":{\"online\":1},\"pve2\":{\"online\":$1,\"ip\":\"192.0.2.2\"}}}"; }
members 0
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
is "no multipath device for a LUN that is not attached" no_maps
wwnn=$(sed -n 's/^wwnn: //p' "$conf/100.conf" | tr -d :)
p0=$(sed -n 's/^port0: \([^ ]*\) .*/\1/p' "$conf/100.conf" | tr -d :)
d=/dev/disk/by-npiv
# qm_was TEXT: the last call of qm
qm_was() { tail -n 1 "$R/qm.log"; [ "$(tail -n 1 "$R/qm.log")" = "$1" ]; }
fails "attach with a wrong LUN" "no LUN 7" "$tool" attach 100 7
is "attach" "$tool" attach 100
is "attach adds one disk for each LUN" \
    qm_was "set 100 --scsi0 $d/$wwnn-naa.a,backup=0,shared=1 --scsi1 $d/$wwnn-naa.b,backup=0,shared=1"
is "all disks are attached" "$tool" attach 100
has "nothing is left to attach" "$R/out" "attached already"
is "detach by number" "$tool" detach 100 2
is "detach removes the disk" qm_was "set 100 --delete scsi1"
has "multipathd forgets the disk" "$R/multipath.log" "^-w npiv-$wwnn-naa.b$"
is "attach with reservations" "$tool" attach 100 --reservations naa.b
hasnt "nothing to say about its blocks" "$R/out" "do not have 512 bytes"
is "this disk has one path" \
    qm_was "set 100 --scsi1 $d/path/$p0-$storage-lun-2-naa.b,backup=0,scsiblock=1,shared=1"
single=$(sed -n 's/^scsi1: \([^,]*\),.*/\1/p' "$R/$vmdir/100.conf")
is "detach by the disk in the VM" "$tool" detach 100 scsi1
is "detach removes the disk" qm_was "set 100 --delete scsi1"
put block_size 4096
is "attach with reservations, 4096 bytes per block" "$tool" attach 100 --reservations naa.b
has "it warns about large requests" "$R/out" "the blocks of LUN 2 do not have 512 bytes"
is "the disk is attached" qm_was "set 100 --scsi1 $single,backup=0,scsiblock=1,shared=1"
is "detach it" "$tool" detach 100 2
is "attach without reservations" "$tool" attach 100 2
hasnt "normal disks can have such blocks" "$R/out" "do not have 512 bytes"
is "detach it again" "$tool" detach 100 2
put block_size 512
fails "detach of a disk that is not attached" "no LUN scsi2" "$tool" detach 100 scsi2
is "logout" "$tool" logout 100
is "no virtual port is left" no_vports
is "no multipath device is left" no_maps
is "the node is removed" lacks "^node" "$conf/100.conf"

disks="scsihw: virtio-scsi-single
hookscript: local:snippets/pve-npiv
scsi0: $d/$wwnn-naa.a,backup=0,shared=1
scsi3: $single,backup=0,scsiblock=1,shared=1"
put $vmdir/100.conf "$disks"
is "start" start 100
is "the start logs in" two_vports
is "the start makes the multipath device" grep -qx "mpath-npiv-$wwnn-naa.a" "$R"/sys/block/dm-*/dm/uuid
is "start with ports that are left over" start 100
is "luns" "$tool" luns 100
has "luns shows the disks of the VM" "$R/out" "2 of 2 *scsi0$"
has "luns shows a disk with one path" "$R/out" "2 of 2 *scsi3 (one path)$"
# The disk stays in the running VM if hotplug is turned off
cp "$R/$vmdir/100.conf" "$R/saved"
touch "$R/no_hotplug"
: > "$R/multipath.log"
fails "detach without hotplug" "VM 100 uses scsi0 until you stop it" "$tool" detach 100 scsi0
has "it warns about the number" "$R/out" "Until then, do not use the number of this LUN"
is "the multipath device stays" grep -qx "mpath-npiv-$wwnn-naa.a" "$R"/sys/block/dm-*/dm/uuid
is "multipathd does not forget the disk" [ ! -s "$R/multipath.log" ]
cp "$R/saved" "$R/$vmdir/100.conf"
fails "detach of a disk with one path without hotplug" "VM 100 uses scsi3 until you stop it" "$tool" detach 100 scsi3
rm "$R/no_hotplug"
cp "$R/saved" "$R/$vmdir/100.conf"
is "detach the disk with one path" "$tool" detach 100 scsi3
touch "$R/busy"
fails "detach while the host uses the disk" "still in use on this host" "$tool" detach 100 scsi0
has "it warns about the number" "$R/out" "Until then, do not use the number of this LUN"
rm "$R/busy"
cp "$R/saved" "$R/$vmdir/100.conf"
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
is "start" start 100
echo "npiv-$wwnn-naa.b" > "$R/late_map"
is "stop while multipathd is not done with a new disk" stop 100
is "no multipath devices are left" no_maps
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
fails "start without LUNs" "^  scsi0: naa.a: missing$" start 100
is "a failed start logs out" no_vports
is "luns while the VM is stopped" "$tool" luns 100
has "luns shows what is missing" "$R/out" "naa.a *- *missing *scsi0$"
printf '1 naa.a\n2 naa.b\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"

# The ports were logged in on another node
there() { sed -i '/^node:/d' "$conf/100.conf"; echo "node: pve2" >> "$conf/100.conf"; }
is_there() { grep -x "node: pve2" "$conf/100.conf" && no_vports; }
there
fails "start while the other node is offline" "takeover 100" start 100
cp "$conf/100.conf" "$R/saved"
fails "remove while the other node is offline" "takeover 100" "$tool" remove 100
cp "$R/saved" "$conf/100.conf"
put $vmdir/100.conf "$disks"
is "the ports stay with the other node" is_there
rm "$R/etc/pve/.members"
fails "start without the list of the nodes" "cannot read .*members" start 100
fails "takeover without the list of the nodes" "cannot read .*members" "$tool" takeover 100
put etc/pve/.members '{"nodelist":'
fails "start with a broken list of the nodes" "no list of the nodes" start 100
put etc/pve/.members '{"nodename":"pve1"}'
touch "$R/etc/pve/corosync.conf"
fails "start without a connection to the cluster" "no list of the nodes" start 100
put etc/pve/.members '{"nodelist":{"pve1":{"online":1}}}'
fails "start if the other node is unknown" "not in this cluster" start 100
is "the ports stay with the other node" is_there
members 1
fails "takeover while the other node is online" "pve2 is online" "$tool" takeover 100
printf '#!/bin/sh\necho "$*" >> "$PVE_NPIV_ROOT/ssh.log"\nexit 1\n' > "$R/bin/ssh"
chmod 755 "$R/bin/ssh"
fails "start if the logout on the other node fails" "may still be logged in on node pve2" start 100
has "the other node is asked for it" "$R/ssh.log" "root@192.0.2.2 pve-npiv logout 100$"
sed -i 's/exit 1/exit 0/' "$R/bin/ssh"
is "start after the logout on the other node" start 100
has "the node has changed" "$conf/100.conf" "^node: pve1$"
is "stop" stop 100
members 0
there
is "takeover" "$tool" takeover 100
is "start after the takeover" start 100
is "stop" stop 100

# High availability: the node was fenced if it had an active watchdog and the
# HA manager has moved the VM to this node after that
ha() { printf 'vm: 1000\n\tstate started\n\nvm: 100\n\tgroup x\n\tstate %s\n\nct: 5\n' "$1" > "$R/etc/pve/ha/resources.cfg"; }
# lrm STATE MODE AGE: the last status of the other node
lrm() { put etc/pve/nodes/pve2/lrm_status "{\"state\":\"$1\",\"mode\":\"$2\",\"timestamp\":$(($(date +%s) - $3))}"; }
# manager NODE STATE [MORE]: where the HA manager has the VM
manager() { put etc/pve/ha/manager_status "{${3:-}\"service_status\":{\"vm:100\":{\"node\":\"$1\",\"state\":\"$2\"}}}"; }
refused() { fails "$1" "takeover 100" start 100; }
mkdir -p "$R/etc/pve/ha"
there
ha started
manager pve1 started
refused "start by HA without a status of the other node"
lrm wait_for_agent_lock active 600
refused "start by HA if the other node had no watchdog"
lrm active restart 600
refused "start by HA if the other node has stopped its watchdog"
lrm active active 20
refused "start by HA before the watchdog has expired"
lrm active active 130
ha ignored
refused "start of a VM that HA ignores"
ha started
manager pve2 started
refused "start after the VM was moved by hand"
manager pve1 freeze
refused "start of a VM that HA has frozen"
manager pve1 started '"disarm":{"mode":"freeze","state":"disarmed"},'
refused "start while HA is disarmed"
rm "$R/etc/pve/ha/manager_status"
refused "start without a status of the HA manager"
put etc/pve/ha/manager_status '{"service_status":'
refused "start with a broken status of the HA manager"
put etc/pve/ha/manager_status '{"service_status":[]}'
refused "start with an unknown status of the HA manager"
is "only one line about it" [ "$(wc -l < "$R/out")" -eq 1 ]
is "the ports stay with the other node" is_there
manager pve1 started
is "start by HA after the other node was fenced" start 100
is "stop" stop 100
rm -r "$R/etc/pve/ha"

# a restored copy, and a copied configuration
put $vmdir/103.conf "scsi0: $d/$wwnn-naa.a,backup=0,shared=1"
fails "start of a copy" "but not the Fibre Channel port" start 103
put $vmdir/103.conf "scsi0: $single,backup=0,scsiblock=1,shared=1"
fails "start of a copy, one path" "but not the Fibre Channel port" start 103
is "login of the original" "$tool" login 100
sed 's/^#.*//' "$conf/100.conf" > "$conf/103.conf"
fails "two VMs with the same port name" "belongs to VM 1.., too" start 103
fails "logout of the copy" "belongs to VM 100" "$tool" logout 103
fails "remove for the copy" "belongs to VM 100" "$tool" remove 103
is "the ports of the original stay" two_vports
fails "the original, too" "belongs to VM 1.., too" start 100
put $vmdir/103.conf "scsi0: $d/$wwnn-naa.a,backup=0,shared=1"
sed -i 's/^\(port.: 20:0.\):02/\1:03/' "$conf/103.conf"
fails "two VMs with the same node name" "belongs to VM 1.., too" start 103
fails "logout of a copy with the same node name" "belongs to VM 100" "$tool" logout 103
is "the ports of the original stay" two_vports
rm "$conf/103.conf"
is "logout of the original" "$tool" logout 100
is "no virtual port is left" no_vports
echo "nonsense" > "$conf/103.conf"
fails "start if the ports of another VM are unknown" "cannot check whether VM 103" start 100
is "no virtual port is left" no_vports
rm "$conf/103.conf"

# A virtual port with our name from somebody else
foreign() {
    echo "$1:$2" > "$R/sys/class/fc_host/host1/vport_create"
    until [ -e "$R/sys/class/fc_vports/vport-1:0-0/port_name" ]; do sleep 0.1; done
}
delete_foreign() {
    echo "$1:$2" > "$R/sys/class/fc_host/host1/vport_delete"
    while [ -e "$R/sys/class/fc_vports/vport-1:0-0" ]; do sleep 0.1; done
}
foreign "$p0" "$wwnn"
fails "start with a virtual port from somebody else" "has not created it" start 100
fails "login with it" "has not created it" "$tool" login 100
fails "logout with it" "has not created it" "$tool" logout 100
fails "attach with it" "has not created it" "$tool" attach 100
is "it stays" [ "$(vports)" -eq 1 ]
is "luns" "$tool" luns 100
has "luns shows that it is not ours" "$R/out" "^port0.*not from pve-npiv"
hasnt "its disks do not belong to the VM" "$R/out" "naa.a .* of "
delete_foreign "$p0" "$wwnn"
foreign "$p0" 2000000000000099
fails "a virtual port with another node name" "has not created it" start 100
is "it stays" [ "$(vports)" -eq 1 ]
delete_foreign "$p0" 2000000000000099

# The storage system shows another LUN with the same number
printf '1 naa.a\n2 naa.c\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"
fails "start with another LUN in place of a disk" "scsi3: .*lun-2-naa.b: the storage system shows naa.c" start 100
is "a failed start logs out" no_vports
fails "attach to this VM" "scsi3: .*lun-2-naa.b: the storage system shows naa.c" "$tool" attach 100
printf '1 naa.a\n2 naa.b\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"
is "start with the right LUNs" start 100
sdev() { echo "$R/sys/devices/pci0/host1/vport-1:0-0/host101/rport-101:0-1/target101:0:0/101:0:0:$1"; }
running() { echo "/usr/bin/kvm -id 100 -name x" | tr ' ' '\0' > "$R/proc/4711/cmdline"; }
running
echo naa.c > "$(sdev 2)/wwid"
fails "rescan of a running VM with another LUN" "scsi3: .*the storage system shows naa.c" "$tool" rescan 100
is "its device stays" [ ! -e "$(sdev 2)/delete" ]
echo naa.b > "$(sdev 2)/wwid"
mkdir -p "$R/perl/PVE/QemuServer"
echo 'package PVE::QemuServer::Monitor; sub mon_cmd { return [] } 1;' > "$R/perl/PVE/QemuServer/Monitor.pm"
rescan() { PERL5LIB=$R/perl "$tool" rescan 100; }
is "rescan of a running VM" rescan
# The filter for LVM was changed since the VM has started
scan=$R/sys/class/scsi_host/host101/scan
mkdir -p "${scan%/*}"
: > "$scan"
printf 'devices { global_filter=["a|.*|"] }\n' > "$R/etc/lvm/lvm.conf"
fails "attach to a running VM if LVM accepts its disks" "global_filter has" "$tool" attach 100
fails "rescan of this VM" "global_filter has" rescan
fails "login of this VM" "global_filter has" "$tool" login 100
is "its ports stay" two_vports
is "the host does not look for new LUNs" [ ! -s "$scan" ]
printf 'devices {\n}\n' > "$R/etc/lvm/lvm.conf"
is "rescan with a filter that works" rescan
is "now the host looks for new LUNs" [ -s "$scan" ]
touch "$R/no_active_path"
fails "rescan if a disk has no path any more" "scsi0: .*none of its paths works" rescan
rm "$R/no_active_path"
echo offline > "$(sdev 2)/state"
fails "rescan if the path of a disk is down" "scsi3: .*the path is offline" rescan
rm "$R/proc/4711/cmdline"
printf '1 naa.a\n2 naa.c\n' > "$R/luns.1"
is "stop" stop 100
is "detach the wrong disk" "$tool" detach 100 scsi3
is "attach the new LUN" "$tool" attach 100 --reservations naa.c
is "start with the new LUN" start 100
is "stop" stop 100
printf '1 naa.a\n2\n' > "$R/luns.1"
fails "start if the LUN has no WWID any more" "shows a LUN without a WWID" start 100
put $vmdir/100.conf "$disks"
printf '1 naa.a\n2 naa.b\n5\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"
is "attach all with a LUN without a WWID" "$tool" attach 100
has "it says that this LUN is not attached" "$R/out" "does not report a WWID for LUN 5\."
is "it is not attached" lacks "lun-5\|_none" "$R/$vmdir/100.conf"
fails "attach a LUN without a WWID" "does not report a WWID for LUN 5\." "$tool" attach 100 5
printf '1 naa.a\n2 naa.b\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"

# A device that exists, but cannot be used
put $vmdir/100.conf "scsi0: $d/$wwnn-naa.a,backup=0,shared=1"
touch "$R/no_active_path"
fails "start without a working path" "scsi0: naa.a: none of its paths works" start 100
rm "$R/no_active_path"
echo sdz > "$R/wrong_link"
fails "start with a wrong link" "scsi0: naa.a: udev has not made the link" start 100
rm "$R/wrong_link"
echo sdbc > "$R/extra_path"
fails "start with a path to another LUN" "scsi0: naa.a: its path sdbc leads to naa.b" start 100
rm "$R/extra_path"
put $vmdir/100.conf "scsi3: $single,backup=0,scsiblock=1,shared=1"
put rport_state Blocked
fails "start with a disk whose path is down" "the path is Blocked" start 100
put rport_state Online
is "a failed start logs out" no_vports

# WWIDs that look the same if characters are lost
put $vmdir/100.conf "scsihw: virtio-scsi-single"
printf '1 t10.A-B_C\n2 t10.A-B,C\n3 t10.A-B C\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"
is "attach LUNs with similar WWIDs" "$tool" attach 100
is "each one is a disk with its own name" qm_was "set 100 --scsi0 $d/$wwnn-t10.A-B_5FC,backup=0,shared=1 --scsi1 \
$d/$wwnn-t10.A-B_2CC,backup=0,shared=1 --scsi2 $d/$wwnn-t10.A-B_20C,backup=0,shared=1"
is "start" start 100
is "stop" stop 100
printf '1 naa.a\n2 naa.b\n' > "$R/luns.1"
cp "$R/luns.1" "$R/luns.2"

# Two changes at the same time
put $vmdir/100.conf "scsihw: virtio-scsi-single"
is "login" "$tool" login 100
"$tool" attach 100 1 > "$R/out1" 2>&1 &
one=$!
"$tool" attach 100 2 > "$R/out2" 2>&1 &
is "two calls of attach, the first" wait $one
is "two calls of attach, the second" wait $!
is "both LUNs are attached" [ "$(grep -c "^scsi[01]: .*naa.[ab]," "$R/$vmdir/100.conf")" -eq 2 ]
is "they have different numbers" [ "$(sed -n 's/^\(scsi[0-9]*\):.*/\1/p' "$R/$vmdir/100.conf" | sort -u | wc -l)" -eq 2 ]
"$tool" detach 100 1 > "$R/out1" 2>&1 &
one=$!
"$tool" detach 100 2 > "$R/out2" 2>&1 &
is "two calls of detach, the first" wait $one
is "two calls of detach, the second" wait $!
touch "$R/edit"
fails "attach while somebody else changes the VM" "modified configuration" "$tool" attach 100 1
rm "$R/edit"
is "the change is kept" grep "^# edited" "$R/$vmdir/100.conf"
is "logout" "$tool" logout 100
put $vmdir/100.conf "$disks"

# The disks are in the notes after a restore
notes="#my notes%3A 100%25
#scsi0%3A $d/$wwnn-naa.a,backup=0,discard=on,shared=1,size=1G
#scsi4: $single,backup=0,scsiblock=1,shared=1
#- the end"
put $vmdir/100.conf "$notes
boot: order=scsi4"
is "restore" "$tool" restore 100
has "the disk has its number and its options" "$R/$vmdir/100.conf" \
    "^scsi0: $d/$wwnn-naa.a,backup=0,discard=on,shared=1,size=1G$"
has "so has the disk with one path" "$R/$vmdir/100.conf" "^scsi4: $single,backup=0,scsiblock=1,shared=1$"
is "the other notes stay" [ "$(grep '^#' "$R/$vmdir/100.conf")" = "#my notes%3A 100%25
#- the end" ]
is "start of the restored VM" start 100
is "stop" stop 100
fails "restore again" "no disks from pve-npiv in the notes" "$tool" restore 100
old=2000020000000009
put $vmdir/100.conf "$(echo "$notes" | sed "s/$wwnn/$old/; s/$p0/2001020000000009/; /notes\|end/d")"
is "restore with new port names" "$tool" restore 100
has "the disk has the new name" "$R/$vmdir/100.conf" "^scsi0: $d/$wwnn-naa.a,backup=0,discard=on,"
has "so has the disk with one path" "$R/$vmdir/100.conf" "^scsi4: $single,backup=0,scsiblock=1,shared=1$"
is "there are no notes any more" lacks "^#" "$R/$vmdir/100.conf"
# restore_fails TEXT PATTERN LINE: with this line in addition to the notes
restore_fails() {
    put $vmdir/100.conf "$notes
$3"
    cp "$R/$vmdir/100.conf" "$R/saved"
    fails "$1" "$2" "$tool" restore 100
    is "nothing was changed" cmp "$R/$vmdir/100.conf" "$R/saved"
}
restore_fails "restore if a LUN is missing" "scsi5: naa.c: the storage system does not show" "#scsi5: $d/$old-naa.c,backup=0"
restore_fails "restore if the number is in use" "scsi4: naa.b: the VM has another disk scsi4" "scsi4: local:1"
restore_fails "restore if the LUN is attached" "scsi0: naa.a: this LUN is attached as scsi7" "scsi7: $d/$wwnn-naa.a,backup=0"
restore_fails "restore of the same LUN twice" "scsi6: naa.a: the notes have this LUN more than once" "#scsi6: $d/$old-naa.a"
restore_fails "restore of the same number twice" "^  scsi0: naa.a, naa.c$" "#scsi0: $d/$old-naa.c"
running
restore_fails "restore of a running VM" "VM 100 is running, stop it first" "memory: 512"
rm "$R/proc/4711/cmdline"
put $vmdir/100.conf "$disks"
is "logout" "$tool" logout 100

is "remove" "$tool" remove 100
has "remove deletes the disks" "$R/qm.log" "^set 100 --delete scsi0,scsi3,hookscript$"
is "the configuration is removed" [ ! -e "$conf/100.conf" ]

# LVM
lvm=$R/etc/lvm/lvm.conf
mkdir -p "$R/etc/lvm"
ours='"r|^/dev/disk/by-npiv/|"'
# The patterns that LVM uses
patterns() { lvmconfig --type full devices/global_filter | grep -o '"[^"]*"' | xargs -d '\n'; }
is "LVM is there" patterns
# filter TEXT FILE PATTERNS: lvm.conf, and what the filter has after ours then
filter() {
    printf '%b' "$2" > "$lvm"
    cp "$lvm" "$R/lvm.old"
    is "LVM filter, $1" "$tool" lvm-filter on
    is "LVM uses the filter, $1" [ "$(patterns)" = "$ours${3:+ $3}" ]
    cp "$lvm" "$R/lvm.new"
    "$tool" lvm-filter on > /dev/null 2>&1
    is "it is not added twice, $1" cmp "$lvm" "$R/lvm.new"
    "$tool" lvm-filter off
    sed 's/=\("[^"]*"\)/=[\1]/' "$R/lvm.old" > "$R/lvm.new"
    is "it is removed, $1" cmp "$lvm" "$R/lvm.new"
}
filter "no filter" 'devices {\n\t# global_filter = [ "a|.*|" ]\n}\n' ''
filter "filter of Proxmox VE" 'devices {\n}\ndevices {\n     # added\n     global_filter=["r|/dev/zd.*|","r|/dev/rbd.*|"]\n}\n' \
    '"r|/dev/zd.*|" "r|/dev/rbd.*|"'
filter "filter over several lines" 'devices {\n\tglobal_filter = [\n\t\t"r|/dev/zd.*|"\n\t]\n}\n' '"r|/dev/zd.*|"'
filter "everything in one line" 'devices { filter=["r|/dev/a|"] global_filter=["r|^/dev/zd|"] }\n' '"r|^/dev/zd|"'
filter "the same entry in another filter" "devices {\\n\\tfilter = [ $ours, \"r|^/dev/zd|\" ]\\n\\tglobal_filter = [ \"r|^/dev/zd|\" ]\\n}\\n" \
    '"r|^/dev/zd|"'
filter "one pattern without a list" 'devices { global_filter="r|^/dev/zd|" }\n' '"r|^/dev/zd|"'
filter "with the section in the name" 'devices/global_filter=["r|^/dev/zd|"]\n' '"r|^/dev/zd|"'
filter "more than one filter" 'devices { global_filter=["r|/dev/a|"] }\ndevices {\n\tglobal_filter=["r|/dev/b|"]\n}\n' '"r|/dev/b|"'
# cannot_add TEXT FILE [LVMLOCAL.CONF]
cannot_add() {
    printf '%b' "$2" > "$lvm"
    printf '%b' "${3-}" > "$R/etc/lvm/lvmlocal.conf"
    cp "$lvm" "$R/lvm.old"
    fails "LVM filter, $1" "Put it at the beginning of the list yourself" "$tool" lvm-filter on
    is "the file stays as it is, $1" cmp "$lvm" "$R/lvm.old"
}
cannot_add "a comment inside of the filter" 'devices {\n\tglobal_filter = # mine\n\t\t[ "r|^/dev/zd|" ]\n}\n'
cannot_add "filter in lvmlocal.conf" 'devices {\n}\n' 'devices {\n\tglobal_filter = [ "r|^/dev/zd|" ]\n}\n'
fails "login, filter in lvmlocal.conf" "Put it at the beginning of the list yourself" "$tool" login 101
is "no virtual port was created" no_vports
# The same if the file has the entry already
printf 'devices {\n}\n' > "$lvm"
mv "$R/etc/lvm/lvmlocal.conf" "$R/lvmlocal"
is "LVM filter before there is lvmlocal.conf" "$tool" lvm-filter on
hasnt "there is no message of LVM" "$R/out" "not found"
cp "$lvm" "$R/lvm.old"
mv "$R/lvmlocal" "$R/etc/lvm/lvmlocal.conf"
fails "LVM filter after that" "Put it at the beginning of the list yourself" "$tool" lvm-filter on
is "the file stays as it is" cmp "$lvm" "$R/lvm.old"
printf 'devices {\n\tglobal_filter = [ %s, "r|^/dev/zd|" ]\n}\n' "$ours" > "$R/etc/lvm/lvmlocal.conf"
is "LVM filter, ours in lvmlocal.conf" "$tool" lvm-filter on
is "the file stays as it is" cmp "$lvm" "$R/lvm.old"
rm "$R/etc/lvm/lvmlocal.conf"
# lvm.conf can be a link
printf 'devices {\n}\n' > "$R/lvm.real"
cp "$R/lvm.real" "$R/lvm.old"
chmod 640 "$R/lvm.real"
# Only root can give a file to somebody else
[ "$(id -u)" -ne 0 ] || chown 12:34 "$R/lvm.real"
owner=$(stat -c '%u:%g %a' "$R/lvm.real")
ln -sf "$R/lvm.real" "$lvm"
is "LVM filter, lvm.conf is a link" "$tool" lvm-filter on
is "LVM uses the filter" [ "$(patterns)" = "$ours" ]
is "it is still a link" [ -L "$lvm" ]
is "the file has the same owner, group and mode" [ "$(stat -c '%u:%g %a' "$R/lvm.real")" = "$owner" ]
is "remove the filter" "$tool" lvm-filter off
is "it is removed from the file behind the link" cmp "$R/lvm.real" "$R/lvm.old"
is "it is still a link" [ -L "$lvm" ]
rm "$lvm"
# Patterns that accept disks of the host
accepts() {
    printf 'devices {\n\tglobal_filter = [ "%s", "r|.*|" ]\n}\n' "$1" > "$lvm"
    if [ "$2" = yes ]; then
        is "the filter can have $1" "$tool" lvm-filter on
    else
        fails "the filter cannot have $1" "has \"a.*by-id/|\"" "$tool" lvm-filter on
        has "the message has the pattern" "$R/out" "global_filter has \"$(printf '%s' "$1" | sed 's/[][*.^$]/\\&/g')\""
    fi
}
for i in id path uuid label partuuid partlabel; do accepts "a|^/dev/disk/by-$i/.*|" yes; done
for i in 'a|/dev/disk/by-id/ata-|' 'a|^/dev/mapper/3600.*|' 'a#^/dev/nvme0n1p3$#' 'a|/dev/md[0-9]|' 'a(/dev/md/root)'; do
    accepts "$i" yes
done
for i in 'a|.*|' 'a|/dev/sd.*|' 'a|^/dev/sdb$|' 'a|/dev/sd[[:digit:]]|' 'a|/dev/mapper/.*|' 'a|/dev/mapper/mpath.*|' \
    'a|/dev/md*|' 'a|/dev/md+*|' 'a|/dev/nvme?|' 'a|^/dev/mapper/3*|' 'a|^/dev/disk/by-id/x|/dev/sd|' 'a#^/dev/disk/by-id/x|/dev/sd#' \
    'a#^/dev/md(0|1)#' 'a|^/dev/disk/by-npiv/|' 'a|/dev/disk/by-i|' 'a|by-id/|' 'a|^^/dev/md|'; do
    accepts "$i" no
done
# LVM has the same entry if there is no filter
printf 'devices {\n\tglobal_filter = [ "a|.*|" ]\n}\n' > "$lvm"
cp "$lvm" "$R/lvm.old"
fails "the filter cannot only have a|.*|" "global_filter has" "$tool" lvm-filter on
is "the file stays as it is" cmp "$lvm" "$R/lvm.old"
# A second list at the end of the file would take its place
printf 'devices {\n\tglobal_filter = # mine\n\t\t[ "a|.*|" ]\n}\n' > "$lvm"
cp "$lvm" "$R/lvm.old"
fails "the filter cannot have a|.*| after a comment" "global_filter has" "$tool" lvm-filter on
is "the file stays as it is" cmp "$lvm" "$R/lvm.old"
fails "login, disks of VMs are accepted" "global_filter has" "$tool" login 101
is "no virtual port was created" no_vports
printf 'devices {\n' > "$lvm"
fails "LVM filter, error in lvm.conf" "cannot read the configuration of LVM" "$tool" lvm-filter on
has "LVM says where it is" "$R/out" "Parse error"
rm "$lvm"
fails "LVM filter without lvm.conf" "cannot read .*lvm.conf" "$tool" lvm-filter on
fails "login without lvm.conf" "cannot read .*lvm.conf" "$tool" login 101
is "no virtual port was created" no_vports
printf 'devices {\n}\n' > "$lvm"
is "login adds the filter" "$tool" login 101
is "LVM uses the filter" [ "$(patterns)" = "$ours" ]
is "logout" "$tool" logout 101

# The udev rule
rm "$R/$rule"
fails "login without the udev rule" "udev rule .* is missing.*Install pve-npiv again" "$tool" login 101
put $rule rule
mkdir -p "$R/etc/udev/rules.d"
ln -s /dev/null "$R/etc/udev/rules.d/57-pve-npiv.rules"
fails "login if the udev rule is turned off" "file .*/etc/udev/rules.d/57-pve-npiv.rules .*Delete this file" "$tool" login 101
is "no virtual port was created" no_vports
rm "$R/etc/udev/rules.d/57-pve-npiv.rules"
is "login with the udev rule" "$tool" login 101
is "logout" "$tool" logout 101

# The installation
printf '#!/bin/sh\n[ "$1" != lvm-filter ]\n' > "$R/bin/pve-npiv"
printf '#!/bin/sh\nexit 1\n' > "$R/bin/udevadm"
cp "$R/bin/udevadm" "$R/bin/systemctl"
chmod 755 "$R"/bin/*
is "installation without udev and lvm.conf" sh "$src/debian/postinst" configure
has "it reports the missing filter" "$R/out" "WARNING.*filter"
has "it reports that udev has no rule" "$R/out" "WARNING.*udevadm control --reload"
rm "$R/bin/udevadm" "$R/bin/pve-npiv" "$R/bin/systemctl"

# names in /dev
put sys/class/fc_host/host7/node_name 0x2000020000000001
put sys/class/fc_host/host7/port_name 0x2001020000000001
put sys/class/fc_remote_ports/rport-7:0-1/port_name 0x5000000000000001
dev=/devices/pci0000:00/0000:05:00.0/host5/vport-5:0-0/host7/rport-7:0-1/target7:0:1/7:0:1:3
n=2000020000000001 place=path/2001020000000001-5000000000000001-lun-3
mkdir -p "$R/sys$dev"
# id TEXT ARGUMENT RESULT
id_is() { "$tool" udev-names "$2" > "$R/out"; is_same "$1" "$3"; }
is_same() { if [ "$(cat "$R/out")" = "$2" ]; then ok "$1"; else bad "$1"; fi; }
fails "no name for a virtual port from somebody else" "not from pve-npiv" "$tool" udev-names $dev/block/sdb
put run/pve-npiv/port-2001020000000001 "100 $n host6"
fails "no name for a port on another adapter" "not from pve-npiv" "$tool" udev-names $dev/block/sdb
put run/pve-npiv/port-2001020000000001 "100 2000020000000002 host5"
fails "no name for a port with another node name" "not from pve-npiv" "$tool" udev-names $dev/block/sdb
fails "no name for a disk of the host" "not behind a virtual port" "$tool" udev-names \
    /devices/pci0000:00/0000:05:00.0/host5/rport-5:0-1/target5:0:1/5:0:1:3/block/sdb
put run/pve-npiv/port-2001020000000001 "100 $n host5"
id_is "name of a disk without a WWID" $dev/block/sdb "none $place-_none"
wwid() { printf '%s\n' "$1" > "$R/sys$dev/wwid"; }
wwid "naa.6001405000000001"
id_is "name of a disk" $dev/block/sdb "$n-naa.6001405000000001 $place-naa.6001405000000001"
id_is "name of a SCSI device" $dev "$n-naa.6001405000000001 $place-naa.6001405000000001"
id_is "name of a partition" $dev/block/sdb/sdb12 "$n-naa.6001405000000001 $place-naa.6001405000000001_part12"
id_is "name of a multipath device" mpath-npiv-$n-naa.6001405000000001 "$n-naa.6001405000000001"
wwid "t10.ACME  DISK, 1 "
id_is "every character counts" $dev/block/sdb \
    "$n-t10.ACME_20_20DISK_2C_201_20 $place-t10.ACME_20_20DISK_2C_201_20"
# A name string of the storage system can have bytes that are not text
printf 'iqn.x\303\0\0\n' > "$R/sys$dev/wwid"
id_is "bytes that are not text" $dev/block/sdb "$n-iqn.x_C3_00_00 $place-iqn.x_C3_00_00"
long=t10.$(printf '%0100d' 0 | tr 0 ' ')
wwid "${long}A"
"$tool" udev-names $dev/block/sdb > "$R/name_a"
wwid "${long}B"
"$tool" udev-names $dev/block/sdb > "$R/name_b"
is "long WWIDs have different names" not cmp -s "$R/name_a" "$R/name_b"
# The UUID of a multipath device can have 128 characters
is "the names of long WWIDs are short enough" sh -c \
    'read -r map path < "$1" && [ ${#map} -le 117 ] && [ ${#path} -le 200 ]' sh "$R/name_a"
is "a name has only characters that udev accepts" not grep '[^A-Za-z0-9 ./_-]' "$R/name_a"
if udevadm verify --help > /dev/null 2>&1; then
    is "udev rule" udevadm verify --resolve-names=never "$here/../udev/57-pve-npiv.rules"
fi

echo "1..$count"
[ $failed -eq 0 ] || { echo "# $failed of $count tests failed"; exit 1; }
