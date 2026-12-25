#!/bin/bash
if ! mount | grep -q '/mnt/hdd'; then
    mount /dev/mapper/encrypted_partition /mnt/hdd
fi