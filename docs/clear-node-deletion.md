# Clear the deletion mark on the Pi

The `raspberrypi` node has been marked for deletion since 5 March 2025. This removes the mark directly in etcd, because the API has no way to do it. The node never disappears, so its pods, volumes, and network stay as they are.

**Expected downtime:** none. Book 30 minutes anyway.

Tested on 27 December 2026 in a NixOS VM with the same K3s, Cilium, and Longhorn versions and the same `k3s.nix`.

Until this is done:

- **Don't clear the node's finalizer.** That finishes the deletion. Cilium then loses its record of the `10.42.0.0/24` pod range, and Kubernetes deletes every pod on the node.
- **Don't add a second server.** K3s would remove the Pi from etcd about 10 seconds after the new server becomes a voter.

All commands run on the Mac, in fish, from the home network. They use IP addresses, so they work without Pi-hole.

## The day before

Download the tools. They come from the versions pinned in `nixos/flake.lock`.

```fish
set pi xxczaki@10.10.10.10
ssh $pi "sudo nix build --inputs-from 'github:xxczaki/homelab?dir=nixos' nixpkgs-unstable#etcd -o /root/node-etcd"
ssh $pi "sudo nix build --inputs-from 'github:xxczaki/homelab?dir=nixos' nixpkgs-unstable#python3 -o /root/node-python"
ssh $pi "sudo curl -fsSLo /root/node-unmark.py https://raw.githubusercontent.com/xxczaki/homelab/main/scripts/node-unmark.py"
ssh $pi "sudo sha256sum /root/node-unmark.py"
```

**Stop if** the checksum is not `2ed669bf7d10ac87c91d3b2f5f1bbef32ef6152b5cc51dd63d05bdbab0f9b2d9`.

## 1. Check that the cluster is healthy

Set the variables again if this is a new terminal:

```fish
set pi xxczaki@10.10.10.10
set unmark "sudo env PATH=/root/node-etcd/bin /root/node-python/bin/python3 /root/node-unmark.py"
```

```fish
ssh $pi "sudo k3s kubectl version"
ssh $pi "sudo k3s kubectl get nodes"
ssh $pi "sudo k3s kubectl get pods -A | grep -vE ' (Running|Completed) '"
ssh $pi "sudo k3s kubectl get volumes.longhorn.io,backupvolumes.longhorn.io -n longhorn"
```

**Stop if:**

- the server version is not `v1.37.3+k3s1`, the version this was tested on
- there is more than one node, or it isn't `Ready`
- a pod is listed other than the header
- a volume isn't `attached` and `healthy`, or its last backup is older than a day

If you want the Mac to have DNS even when Pi-hole is down: `networksetup -setdnsservers Wi-Fi 1.1.1.1`. Undo it later with `networksetup -setdnsservers Wi-Fi Empty`.

## 2. Back up etcd

```fish
ssh $pi "sudo k3s etcd-snapshot save --name before-node-fix"
set snap (ssh $pi "sudo sh -c 'ls -t /var/lib/rancher/k3s/server/db/snapshots/before-node-fix-* | head -1'")
echo $snap
```

Together, the snapshot and the K3s token give access to every Secret in the cluster. Keep them only on the Pi and in the `Homelab` vault. These commands send them there without writing them to the Mac or showing them:

```fish
ssh $pi "sudo cat $snap" | op document create - --vault Homelab --title "K3s snapshot before node fix" --file-name before-node-fix
ssh $pi "sudo cat /var/lib/rancher/k3s/server/token" | op document create - --vault Homelab --title "K3s server token" --file-name token
```

Compare the copies with the originals:

```fish
ssh $pi "sudo sha256sum $snap /var/lib/rancher/k3s/server/token"
op document get "K3s snapshot before node fix" --vault Homelab | shasum -a 256
op document get "K3s server token" --vault Homelab | shasum -a 256
```

**Stop if** `$snap` is empty or the checksums don't match.

## 3. Look at the mark

This only reads:

```fish
ssh $pi "$unmark check raspberrypi"
```

**Stop unless** it shows all of these:

- `uid: d2a83de9-0fb7-4716-ac11-0d5269869dd0`
- `deletion: 2025-03-05T08:52:37+00:00`
- `round trip: ok, nothing written`

## 4. Clear it

```fish
ssh $pi "$unmark apply raspberrypi /root/node-mark.bin"
```

It saves the old object to `/root/node-mark.bin` first. If the node changes at the same moment, it reads it again and retries.

**Expect** `deletion: not marked` with the same UID at the end. If it stops with an error, run `check` again to see whether anything was written.

## 5. Check the result

Wait a minute, then:

```fish
ssh $pi "sudo k3s kubectl get node raspberrypi -o jsonpath='{.metadata.uid} [{.metadata.deletionTimestamp}] {.spec.podCIDRs}{\"\n\"}'"
ssh $pi "sudo k3s kubectl get ciliumnode raspberrypi -o jsonpath='{.spec.ipam.podCIDRs}{\"\n\"}'"
ssh $pi "sudo k3s kubectl get cm -n kube-system coredns -o jsonpath='{.data.NodeHosts}'"
ssh $pi "sudo journalctl -u k3s --since '-1min' | grep -c 'due to node delete'"
ssh $pi "sudo k3s kubectl get pods -A | grep -vE ' (Running|Completed) '"
dig +short github.com @10.10.10.53
```

**Expect:**

- the UID from step 3, empty brackets, and `10.42.0.0/24` with `2001:cafe:42::/64`
- the same two ranges for Cilium
- `raspberrypi` listed with both of its addresses
- `0` log lines
- no unhealthy pods
- an answer from Pi-hole

K3s doesn't need a restart.

## Ways back

**Put the mark back.** Use this if something reacts badly after step 4. The cluster returns to the state it was in before. To clear the mark again later, repeat step 4 with a new file name.

```fish
ssh $pi "$unmark undo raspberrypi /root/node-mark.bin"
```

**Restore the snapshot.** Only if etcd itself is broken. The mark comes back too, and everything that changed in the cluster since step 2 is lost. Pods keep running, but the API is down for a minute or more:

```fish
ssh $pi "sudo systemctl stop k3s"
set k3s (ssh $pi "systemctl show k3s -p ExecStart --value | grep -o 'argv\[\]=[^;]*' | cut -d= -f2-")
echo $k3s
ssh $pi "sudo $k3s --cluster-reset --cluster-reset-restore-path=$snap"
```

`$k3s` should look like `/nix/store/…/bin/k3s server --config /nix/store/…-k3s-config.yaml`. The last command must end with `Managed etcd cluster membership has been reset`. K3s logs that as an error, along with a few `503 response` lines, and both are normal here. Then:

```fish
ssh $pi "sudo systemctl start k3s"
```

The previous database stays in `/var/lib/rancher/k3s/server/db/etcd-old-*`.

## Afterwards

After a week without problems, delete the leftovers. In a new terminal, set `$pi` and `$snap` again as above. Keep the token in 1Password, since every future restore on a new disk needs it.

```fish
ssh $pi "sudo rm /root/node-mark.bin /root/node-unmark.py /root/node-etcd /root/node-python"
ssh $pi "sudo k3s etcd-snapshot delete $(basename $snap)"
op document delete "K3s snapshot before node fix" --vault Homelab
```
