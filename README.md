# pve-npiv

Fibre Channel ports for virtual machines, for Proxmox Virtual Environment.

pve-npiv gives a virtual machine (VM) its own port in the SAN, with its own
WWPN. You zone the VM and map LUNs to it like to any other server, and the guest
sees them as SCSI disks. It works with every guest that has a driver for the
SCSI controllers of Proxmox VE, and the VM can boot from a LUN.

**Nobody has tried pve-npiv with a real Fibre Channel adapter yet.** It has only
been used with Fibre Channel in software: the FCoE driver of Linux and the
storage system LIO. Try it with a VM that you can lose.
[Reports](https://github.com/MinersWin/pve-npiv/issues) are welcome, also if
everything works.

It uses NPIV, a function of the Fibre Channel adapters in the host: many ports
share one adapter. Proxmox VE stays as it is. pve-npiv is one program that
Proxmox VE runs as hookscript of the VM, and one udev rule.

There are two other ways to give a LUN to a VM:

- Map the LUN to the hosts and pass the disk through (`qm set 100 --scsi1
  /dev/disk/by-id/...`). Then the storage system only knows the hosts. All hosts
  of the cluster see the LUNs of all VMs, all the time. With pve-npiv, a LUN is
  only visible to the port of its VM, and only on the host where this port is
  logged in. Normally that is while the VM runs.
- Pass the whole adapter through with PCI passthrough. The VM then has a port of
  its own, but neither the host nor any other VM can use that adapter.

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

You can also install it without a package. `make install` copies the files and
sets up LVM and udev, but you have to install `multipath-tools` yourself.
`make uninstall` removes the files again.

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

Map each LUN to one VM only, unless the guests are a cluster that shares it.
pve-npiv does not notice if two VMs have the same LUN, and they would destroy each
other's data.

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
| `pve-npiv takeover VMID` | confirm that the node where the ports were logged in is switched off, see [below](#migration-and-high-availability) |
| `pve-npiv luns VMID` | show the LUNs, their paths and disks |
| `pve-npiv attach VMID [--reservations] [LUN]...` | add all LUNs to the VM, or some of them. `--reservations` is for [persistent reservations](#persistent-reservations) |
| `pve-npiv detach VMID LUN...` | remove LUNs from the VM |
| `pve-npiv restore VMID` | add the disks again after you have restored the VM from a [backup](#backups-snapshots-and-copies) |
| `pve-npiv rescan VMID` | look for new LUNs, new sizes and new paths |
| `pve-npiv remove VMID` | remove the ports and their disks from the VM |

`attach`, `detach` and `rescan` also work while the VM runs. After you have
grown a LUN on the storage system, `rescan` tells the guest.

## When the ports are logged in

The ports log in before the VM starts, and out after it has stopped. `login` and
`attach` also log them in while the VM is stopped. They then stay logged in, and
the host sees the LUNs, until the VM has run or you use `pve-npiv logout 100`.
They are also logged out while the VM is hibernated, but not while it is paused.

If something on the host still uses a LUN when the VM stops, for example a
mounted file system, the ports stay logged in and the next start of the VM fails.
The error message names the device. The VM can start again when nothing on the
host uses it any more.

## If the LUNs change

A disk of the VM is tied to the WWID of its LUN, not to the number. If the storage
system shows another LUN with the same number later, the VM does not start. A
running VM, however, goes on and writes to the new LUN, and only a later `rescan`
reports an error. So remove the disk before you use the number for another LUN,
and attach the new LUN after that:

```
pve-npiv detach 100 scsi1
pve-npiv attach 100 5
```

If disks are missing in the option `hotplug` of the VM, Proxmox VE cannot remove
them while the VM is running. `detach` then ends with an error, and you have to
stop the VM before you use the number again.

You cannot attach a LUN if the storage system does not report a WWID for it. There
would be no way to notice such a change.

The WWID is part of the name of the disk. There, and in the output of pve-npiv,
all characters except letters, digits, dots and hyphens are written as `_` and
their hexadecimal code: a space is `_20`. If a WWID is too long for a device
name, its SHA-256 hash is used.

## Several paths

The host does the multipathing, with `multipathd` from Debian. The guest sees
one disk for each LUN and needs no configuration. The VM also starts if one fabric
is down.

If a path fails, I/O pauses and goes on with another path. How long this takes
depends on the failure. When the adapter reports that a link or a port is gone,
it is about five seconds with the default settings of multipathd
(`fast_io_fail_tmo`). When the link stays up and the storage system just does not
answer, the SCSI commands have to time out first, which takes 30 seconds or more.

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

Clusters whose nodes are VMs often need SCSI persistent reservations. The normal
disks do not support them. `pve-npiv attach 100 --reservations 5` attaches LUN 5
in a way that does.

The commands of the guest then go directly to the LUN. A reservation belongs to
one path, so this disk has only one: if the path fails, the guest gets I/O errors
and the cluster has to move to its other node.

Because of errors in QEMU 11.1, such a VM has some restrictions. A VM that only has
normal disks is not affected.

- If the LUN has blocks of 4096 bytes, large requests of the guest can fail with I/O
  errors, because QEMU tells the guest a limit that is eight times too high.
  `pve-npiv attach` tells you if a LUN does not have blocks of 512 bytes. See
  [below](#luns-with-blocks-of-4096-bytes) for what to do in the guest.
- Do not hibernate it (`qm suspend 100 --todisk 1`). If the guest has registered
  a key for reservations, the VM cannot be resumed. You then have to discard the
  saved state with `qm set 100 --delete vmstate`, and for the guest that is like a
  power failure. If the LUN has blocks of 4096 bytes, the guest gets I/O errors
  after it was resumed.
- Do not pause it, back it up, or add, remove or grow any of its disks while the
  cluster moves to the other node. If the guest takes over a reservation at this
  moment, QEMU can hang, and you have to end it with `qm stop 100`.

There is no warning before you pause or hibernate a VM, because Proxmox VE does not
run a hookscript then.

### LUNs with blocks of 4096 bytes

A Linux guest gets the correct limit when it reads the properties of the disk again:

```sh
echo 1 > /sys/block/sdX/device/rescan
```

This is necessary each time the VM was started or the disk was attached, before the
guest uses the disk. If only the guest reboots and QEMU keeps running, the limit
stays correct, but `qm reboot` starts a new QEMU. With this udev rule, for example in
`/etc/udev/rules.d/90-rescan.rules` in the guest, it happens by itself:

```
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd*", ENV{DEVTYPE}=="disk", ATTR{queue/logical_block_size}=="4096", ATTR{device/rescan}="1"
```

To check the limit, compare `/sys/block/sdX/queue/max_sectors_kb` in the guest with
the disk on the host that the link in `/dev/disk/by-npiv/path` leads to. The value in
the guest must not be greater than `max_sectors_kb` there, and not greater than four
times `max_segments`. Both are in `/sys/block/sdX/queue` and depend on the adapter.

## The host and the contents of the LUNs

The host leaves the contents alone. Otherwise it could mistake the volume group of
a guest for its own. A udev rule and a filter for LVM take care of this, and the
ports do not log in without them. For the LUNs of the VMs,

- there are no links in `/dev/disk`, except in `by-npiv`, and the host does not
  search for partitions,
- LVM does not see the volume groups. The installation adds an entry to
  `global_filter` in `/etc/lvm/lvm.conf` for this,
- Linux software RAID does not start by itself,
- Proxmox VE does not find ZFS pools when it activates a storage.

If your `global_filter` accepts disks, each of these entries must begin with a name
that the disks of the VMs never have, and must not contain another `|` or a `(`.
Otherwise the ports do not log in. Use the links in `/dev/disk/by-id`, for example
`a|^/dev/disk/by-id/ata-.*|`. `by-path`, `by-uuid`, `by-label`, `by-partuuid` and
`by-partlabel` are also allowed, and so are names that begin with `/dev/nvme`,
`/dev/md`, or `/dev/mapper/` and a digit. Entries like `a|.*|`, `a|/dev/sd.*|` or
`a|/dev/mapper/.*|` are not.

If LVM uses a devices file (`use_devicesfile` in `lvm.conf`), it ignores the filter
and uses every device in this file. `lvm lvmdevices` shows them. If a LUN that you
want to give to a VM is among them, remove it with `lvm lvmdevices --deldev` and the
name of the device there, which is not `/dev/sdX` for a LUN with several paths.

This does not stop you from doing it by hand: `zpool import` and `mdadm
--assemble --scan` search all disks, and the LUNs are in the list of disks of the
host as `sdX` and `dm-N`. Do not use or wipe them there.

All this only applies to the ports that pve-npiv has created, not to other
virtual ports on the same adapter. So you can use it on the same host as the
device `spapr-vfc` of [qemu-ppc64](https://github.com/MinersWin/qemu-ppc64), also
with its udev rule and `vfc-npiv shield on`.

## Migration and high availability

The configuration is in `/etc/pve/pve-npiv`, so all nodes have it. The port names
move with the VM, and the zoning stays as it is.

- Migration of a stopped VM works, and so does high availability. The VM
  starts on the other node with the same port names. If its ports are still
  logged in on the old node, they are logged out there first.
- If the old node has failed, high availability starts the VM on another node
  after the watchdog has reset the old one.
- In all other cases, nobody knows whether a node that is offline is really switched
  off: without high availability, while it is disarmed, or if you have moved the
  configuration of the VM to another node by hand. If the old node has only lost its
  network, the VM is still running there, and a second one with the same port names
  would destroy the data. So the start is refused. Make sure that the old node is
  off, then run `pve-npiv takeover 100` and start the VM.
- The start is also refused if the list of the nodes cannot be read, or if the old
  node is not in the cluster any more. In the second case, `takeover` helps, too.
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

The disks have the option `backup=0`: `vzdump` saves the VM without them. Use the
snapshots or the replication of the storage system for the data.

The port names are not in the backup either. Save the file
`/etc/pve/pve-npiv/100.conf`, too. To restore the VM:

1. If the old VM still exists on another host, make sure that it is off, even if you
   cannot reach this host. Otherwise two VMs write to the same LUNs.
2. Restore the backup with the same VMID.
3. If `/etc/pve/pve-npiv/100.conf` is gone, copy it back, without the line that
   begins with `node:`. If you have no copy, `pve-npiv add 100` creates new port
   names, and you have to change the zoning and the LUN mapping.
4. Run `pve-npiv restore 100` and start the VM.

Proxmox VE has put the lines of the disks into the notes of the VM. `restore`
finds the LUNs by their WWID, adds the disks with their old numbers and options,
and deletes these lines from the notes. If a LUN is missing or a number is in use,
it says so and leaves the disks and the notes of the VM as they are.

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

This is from the source of the Linux kernel. Nobody has checked it with real
adapters:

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
  a port that the storage system has refused does not try again by itself. It ends
  with an error if a running VM has a disk that does not work.
- "the switch does not support NPIV or it is disabled for this port": enable NPIV
  for the switch port of the host.
- "storage 'local' is disabled": Proxmox VE runs pve-npiv from the directory for
  snippets of the storage `local`, so this storage must not be disabled. It does not
  need the content type "Snippets".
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

`test/lab.sh` starts two VMs with LUNs from a SAN in software
([fcswitch](https://github.com/MinersWin/fcswitch) and LIO) and tests

- booting from a LUN and zoning,
- that the host leaves LVM, RAID and ZFS on the LUNs alone,
- I/O while the paths fail and come back, and while multipathd restarts,
- persistent reservations,
- LUNs that are added, grown, removed or exchanged while the VM runs,
- reboot, reset and crash of a VM, and a start without all paths or LUNs,
- backup, restore and copies of a VM,
- other virtual ports on the same adapter, and the removal.

It does not cover clusters: no migration and no high availability.

It needs a Proxmox VE machine that nobody depends on, for example a VM. **It
creates the VMs 901, 902 and 903 and deletes them.** It does not start if one of
these numbers is in use by a VM that is not from this test.

## Licence

Copyright (c) 2026 Moritz Mantel

pve-npiv is free software under the GNU Affero General Public License, version 3
or later. The text is in [COPYING](COPYING).

Proxmox is a registered trademark of Proxmox Server Solutions GmbH. QEMU is a
trademark of Fabrice Bellard. Linux is a registered trademark of Linus Torvalds.
This project is not affiliated with, endorsed by or supported by any of them.
