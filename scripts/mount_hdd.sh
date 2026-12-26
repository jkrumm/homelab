#!/bin/bash
# Run by mount-hdd.service. fstab mounts the same disk in parallel at boot, so a failed
# mount still succeeds when /mnt/hdd is mounted by then.
mountpoint -q /mnt/hdd ||
    mount /dev/mapper/encrypted_partition /mnt/hdd ||
    mountpoint -q /mnt/hdd
