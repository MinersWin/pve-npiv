# pve-npiv

Fibre Channel ports for virtual machines, for Proxmox Virtual Environment.

pve-npiv gives a virtual machine (VM) its own port in the SAN, with its own
WWPN. You zone the VM and map LUNs to it like to any other server, and the guest
sees them as SCSI disks. It works with every guest that has a driver for the
SCSI controllers of Proxmox VE, and the VM can boot from a LUN.

It uses NPIV, a function of the Fibre Channel adapters in the host: many ports
share one adapter. Proxmox VE stays as it is. pve-npiv is one program that
Proxmox VE runs as hookscript of the VM, and one udev rule.

There are two other ways to give a LUN to a VM:

- Map the LUN to the hosts and pass the disk through (`qm set 100 --scsi1
  /dev/disk/by-id/...`). Then the storage system only knows the hosts. All hosts
  of the cluster see the LUNs of all VMs, all the time. With pve-npiv, a LUN is
  only visible to the port of its VM, and only while the VM runs.
- Pass the whole adapter through with PCI passthrough. Then the VM has a port of
  its own, but then neither the host nor another VM can use this adapter.

pve-npiv has only been used with the software Fibre Channel stack of Linux.
**Nobody has tried it with a real adapter yet.** Try it with a VM that you can
lose. [Reports](https://github.com/MinersWin/pve-npiv/issues) are welcome, also
if everything works.

## Requirements

- Proxmox VE 9.
- A Fibre Channel adapter with NPIV, for example one that uses the driver `lpfc`
  or `qla2xxx`.
- A Fibre Channel switch with NPIV enabled for the port of the host. A storage
  system that is connected directly, without a switch, does not work.

## Installation

Install it on every node that the VM can run on. As root, in the directory of
this repository:

```
apt install make
make deb
apt install ./pve-npiv_*_all.deb
```

`make install` does the same without a package, and `make uninstall` removes it.

## Quick start

See which ports can carry virtual ports:

```
# pve-npiv ports
PORT   PORT NAME                STATE   SPEED    FABRIC                   DRIVER   VIRTUAL PORTS
host1  21:00:00:00:00:00:00:01  Online  16 Gbit  10:00:00:00:00:00:00:01  qla2xxx  0 of 254
host2  21:00:00:00:00:00:00:02  Online  16 Gbit  10:00:00:00:00:00:00:02  qla2xxx  0 of 254
```

Give ports to VM 100. It gets one in each fabric:

```
# pve-npiv add 100
VM 100 has these ports now:

  PORT   PORT NAME (WWPN)         NODE NAME (WWNN)         VIA
  port0  20:01:02:00:00:00:00:01  20:00:02:00:00:00:00:01  10:00:00:00:00:00:00:01
  port1  20:02:02:00:00:00:00:01  20:00:02:00:00:00:00:01  10:00:00:00:00:00:00:02
```

Zone these two port names with the storage system and map LUNs to them. Many
storage systems can only select ports that have logged in before. `pve-npiv login
100` does this without starting the VM.

Then add the LUNs to the VM and start it:

```
# pve-npiv attach 100
# pve-npiv luns 100
port0:  20:01:02:00:00:00:00:01  Active on host1
port1:  20:02:02:00:00:00:00:01  Active on host2

LUN  SIZE     WWID                                  MODEL      PATHS   DISK
0    32 GiB   naa.60000000000000000000000000000001  ACME DISK  4 of 4  scsi0
1    500 GiB  naa.60000000000000000000000000000002  ACME DISK  4 of 4  scsi1

# qm set 100 --boot order=scsi0
# qm start 100
```

Use the SCSI controller `virtio-scsi-single` if the guest has a driver for it.
The disks can have the usual options of Proxmox VE, for example `discard=on`.

## Commands

| Command | Effect |
| --- | --- |
| `pve-npiv ports` | show the Fibre Channel ports of this host |
| `pve-npiv status` | show the VMs that have virtual ports |
| `pve-npiv add VMID` | give ports to a VM, one in each fabric. With `--via PORT`, once or more, you choose: a port of the host or a fabric |
| `pve-npiv login VMID`, `pve-npiv logout VMID` | log the ports in and out while the VM is stopped |
| `pve-npiv luns VMID` | show the LUNs, their paths and disks |
| `pve-npiv attach VMID [LUN]...` | add all LUNs to the VM, or some of them |
| `pve-npiv detach VMID LUN...` | remove LUNs from the VM |
| `pve-npiv rescan VMID` | look for new LUNs, new sizes and new paths |
| `pve-npiv remove VMID` | remove the ports and their disks from the VM |

`attach`, `detach` and `rescan` also work while the VM runs. After you have
grown a LUN on the storage system, `rescan` tells the guest.

## Several paths

The host does the multipathing, with `multipathd` from Debian. The guest sees
one disk for each LUN and needs no configuration. If a path fails, I/O pauses for
about five seconds and goes on with another path. The VM also starts if one
fabric is down.

If all paths are gone, the setting `no_path_retry` of multipathd decides how
long the VM waits before it gets I/O errors. The default depends on the storage
system, and without an entry for it there is no waiting at all. To make VMs wait
until the storage is back, create `/etc/multipath/conf.d/local.conf` and run
`multipathd reconfigure`. This applies to all multipath devices of the host:

```
overrides {
	no_path_retry queue
}
```

## Persistent reservations

Clusters whose nodes are VMs often need SCSI persistent reservations. The normal disks
do not support them. Attach such a LUN with

```
pve-npiv attach 100 --reservations 5
```

The commands of the guest then go directly to the LUN. A reservation belongs to
one path, so this disk has only one: if the path fails, the guest gets I/O errors
and the cluster has to move to its other node.

## The host and the contents of the LUNs

The host leaves the contents alone. It does not activate RAID, LVM, ZFS or file
systems on these disks, and there are no links to them in `/dev/disk`, except in
`by-npiv`. Otherwise it could use the volume group of a guest as its own. For
LVM, the installation adds an entry to `global_filter` in `/etc/lvm/lvm.conf`. If
your filter also has entries that accept devices (`a|...|`), check that `vgs`
does not show the volume groups of the guests.

While a VM runs, its LUNs still appear in the list of disks of the host, as
`sdX` and `dm-N`. Do not wipe or use them there.

## Migration and high availability

The configuration is in `/etc/pve/pve-npiv`, so all nodes have it. The port names
move with the VM, and the zoning stays as it is.

- Migration of a stopped VM works, and so does high availability. The VM
  starts on the other node with the same port names. If its ports are still
  logged in on the old node, they are logged out there first.
- Live migration is not possible. It needs the LUNs on both nodes at the same
  time, but a port name can only be logged in once. It would take a second set
  of port names for each VM, zoned and mapped as well, and a way to switch over
  that Proxmox VE does not have for hookscripts. If you try, the migration stops
  with an error and the VM goes on running.

If you choose the ports of a host with `--via`, the VM only starts on this host.
For other nodes, add their port names to the line in `/etc/pve/pve-npiv/100.conf`:

```
port0: 20:01:02:00:00:00:00:01 21:00:00:00:00:00:00:01 21:00:00:00:00:00:00:03
```

## Backups, snapshots and copies

The disks have the option `backup=0`: `vzdump` saves the VM without them. After a
restore they are missing in the VM, and `pve-npiv attach` adds them again. Use the
snapshots or the replication of the storage system for the data.

If you want `vzdump` to save a LUN, change this option to `backup=1`. This works
with all disks except those for persistent reservations. A restore does not write
to the LUN. It creates a new disk on a storage of Proxmox VE. Delete the option
`shared=1` from this disk.

Proxmox VE cannot make a snapshot or a clone of a VM with these disks. Two VMs
never get the same port names: the start fails if another VM has them, or if a
disk belongs to the ports of another VM.

## Updates

pve-npiv does not change any program of Proxmox VE, so updates have nothing to
overwrite. You can update both while VMs are running. If an update of LVM asks
about `/etc/lvm/lvm.conf`, keep your version. The next start of a VM adds a
missing filter again.

## Limits

- Only disks work, no tape drives.
- A VM can have 31 of these disks, because Proxmox VE has no more SCSI disks for
  a VM, and 255 ports.
- The guest sees a disk of QEMU, not the vendor and the WWID of the LUN. Disks
  for persistent reservations show both.

### Differences between the drivers

This is from the source of the Linux kernel, not from experience:

| | `lpfc` | `qla2xxx` |
| --- | --- | --- |
| NPIV | on by default. `lpfc_enable_npiv=0` turns it off | on if adapter, firmware and switch support it |
| Link is down when the VM starts | the port logs in when the link is back | the port may need a `pve-npiv rescan` when the link is back |
| Highest LUN number | 255, or the value of the module option `lpfc_max_luns` | 65535 |
| Not possible with | arbitrated loop, NVMe target mode | arbitrated loop |

Linux adds 16384 to the number of a LUN if the storage system uses the flat
addressing method for it. With `lpfc` you need the module option for such LUNs.

## If something does not work

- `pve-npiv luns 100` shows whether the ports are logged in and which LUNs they
  see. Run `pve-npiv rescan 100` after every change of the zoning or mapping:
  a port that the storage system has refused does not try again by itself.
- "the switch does not support NPIV or it is disabled for this port": enable NPIV
  for the switch port of the host.
- If QEMU itself fails to start, the ports stay logged in. The next start cleans
  this up, and `pve-npiv logout 100` does it at once.
- A VM can only have one hookscript. If it already has one, `pve-npiv add` shows
  the line that you have to add to it.
- `journalctl -k` has the messages of the driver, and `journalctl -u multipathd`
  those about paths.

## Uninstallation

Stop the VMs, run `pve-npiv remove VMID` for each of them, and then `apt remove
pve-npiv` on all nodes. The LUNs and their data stay as they are.

## What about iSCSI?

You do not need anything like this for iSCSI. Connect from inside the guest with
its own initiator name, then the storage system also sees the VM. If you
want the connection on the host, use the iSCSI storage of Proxmox VE.

## Tests

`make check` runs the tests that need no privileges and no Proxmox VE.

`test/lab.sh` tests everything with real VMs: boot from a LUN, zoning, lost
paths, reservations, restarts, copies and removal. It needs a Proxmox VE machine
that nobody depends on, for example a VM, and builds a SAN in software with
[fcswitch](https://github.com/MinersWin/fcswitch).

## Licence

Copyright (c) 2026 Moritz Mantel

pve-npiv is free software under the GNU Affero General Public License, version 3
or later. The text is in [COPYING](COPYING).

Proxmox is a registered trademark of Proxmox Server Solutions GmbH. QEMU is a
trademark of Fabrice Bellard. Linux is a registered trademark of Linus Torvalds.
This project is not affiliated with, endorsed by or supported by any of them.
