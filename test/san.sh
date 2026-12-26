#!/bin/bash
# A SAN in software for the tests: two fabrics (fcswitch), each with a port of
# this host and a port of a storage system (tcm_fc). Needs root, fcswitch and
# a machine that nobody depends on.
#
#   san.sh up [IF-A IF-B]         start both fabrics. Another host can be
#                                 connected to these network interfaces
#   san.sh join IF-A IF-B         on the other host: connect it to the fabrics
#   san.sh disk NAME MB|FILE [-]  create a LUN from memory or a file, if there
#                                 is none with this name. With a "-", it has no
#                                 serial number and does not report a WWID
#   san.sh map FABRIC WWPN LUN NAME   show a LUN to a port name, a or b
#   san.sh unmap FABRIC WWPN LUN
#   san.sh switch FABRIC COMMAND...   send a command to the switch
#
# Copyright (c) 2026 Moritz Mantel
# SPDX-License-Identifier: AGPL-3.0-or-later
set -eu

core=/sys/kernel/config/target/core
fc=/sys/kernel/config/target/fc

# port FABRIC host|storage: number of the interface
port() {
    case $1$2 in
    ahost) echo 0 ;; astorage) echo 1 ;; bhost) echo 2 ;; bstorage) echo 3 ;;
    *) echo "fabrics are a and b" >&2; exit 2 ;;
    esac
}
tpg() { echo "$fc/20:00:02:fc:00:00:00:0$(port "$1" storage)/tpgt_1"; }
# fcoe INTERFACE...: make Fibre Channel ports of network interfaces
fcoe() {
    local i c
    for i in "$@"; do
        ip link set "$i" mtu 2500 up
        echo "$i" > /sys/bus/fcoe/ctlr_create
        for c in "/sys/class/net/$i"/ctlr_*; do echo 1 > "$c/enabled"; done
    done
}
colons() { echo "$1" | tr -d : | sed 's/../&:/g; s/:$//'; }

case ${1:-} in
up)
    modprobe -a veth fcoe tcm_fc target_core_mod
    mountpoint -q /sys/kernel/config || mount -t configfs configfs /sys/kernel/config
    mkdir -p /var/target/pr
    sysctl -qw net.core.netdev_max_backlog=100000
    for i in 0 1 2 3; do
        ip link add fc$i mtu 2500 txqueuelen 10000 address 02:fc:00:00:00:0$i type veth \
            peer name sw$i mtu 2500 txqueuelen 10000 address 02:fc:00:00:ff:0$i
        ip link set sw$i up
        ip link set fc$i up
    done
    for i in "${@:2}"; do ip link set "$i" mtu 2500 promisc on up; done
    # shellcheck disable=SC2086
    nohup fcswitch -s /run/fabric-a.sock -w 10000000000000aa sw0 sw1 ${2:-} > /run/fabric-a.log 2>&1 &
    # shellcheck disable=SC2086
    nohup fcswitch -s /run/fabric-b.sock -w 10000000000000bb sw2 sw3 ${3:-} > /run/fabric-b.log 2>&1 &
    sleep 1
    fcoe fc1 fc3 fc0 fc2
    for f in a b; do
        for _ in $(seq 100); do
            [ "$("$0" switch $f logins | grep -c fc)" -ge 2 ] && break
            sleep 0.2
        done
        mkdir -p "$(tpg $f)"
    done
    ;;
join)
    modprobe fcoe
    fcoe "$2" "$3"
    ;;
disk)
    ! ls -d $core/*/"$2" > /dev/null 2>&1 || exit 0
    if [ -e "$3" ]; then
        dir=$core/fileio_0/$2
        mkdir -p "$dir"
        echo "fd_dev_name=$3,fd_dev_size=$(stat -c %s "$3")" > "$dir/control"
    else
        dir=$core/rd_mcp_0/$2
        mkdir -p "$dir"
        echo "rd_pages=$(($3 * 256))" > "$dir/control"
    fi
    echo 1 > "$dir/enable"
    # The WWID of the LUN is made from the hexadecimal digits in this
    [ $# -gt 3 ] || echo "$2" | md5sum | cut -c 1-32 > "$dir/wwn/vpd_unit_serial"
    ;;
map)
    t=$(tpg "$2")
    acl=$t/acls/$(colons "$3")
    lun=$t/lun/lun_$(($(find "$t/lun" -mindepth 1 -maxdepth 1 -name 'lun_*' | wc -l)))
    for l in "$t"/lun/lun_*; do [ ! -e "$l/$5" ] || lun=$l; done
    [ -d "$lun" ] || { mkdir "$lun"; ln -s $core/*/"$5" "$lun/$5"; }
    [ -d "$acl" ] || mkdir "$acl"
    mkdir "$acl/lun_$4"
    ln -s "$lun" "$acl/lun_$4/disk"
    ;;
unmap)
    lun=$(tpg "$2")/acls/$(colons "$3")/lun_$4
    rm "$lun/disk"
    rmdir "$lun"
    ;;
switch)
    f=$2
    shift 2
    fcswitch -s "/run/fabric-$f.sock" -c "$@"
    ;;
*)
    sed -n '2,/^# Copyright/{/Copyright/!s/^# \{0,1\}//p}' "$0"
    exit 2
    ;;
esac
