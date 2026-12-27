#!/usr/bin/env python3
"""Clear (or put back) the deletion mark on a Kubernetes Node, directly in etcd.

  node-unmark.py check <node>
  node-unmark.py apply <node> <backup-file>
  node-unmark.py undo  <node> <backup-file>

Only metadata.deletionTimestamp (field 9) and deletionGracePeriodSeconds
(field 10) are touched. Every other byte is copied as it is, so fields this
script does not know about survive. The write only goes through if the object has
not changed since it was read.
"""
import base64, datetime, json, os, subprocess, sys

TLS = os.environ.get("K3S_ETCD_TLS", "/var/lib/rancher/k3s/server/tls/etcd")
ETCDCTL = ["etcdctl", "--endpoints=https://127.0.0.1:2379", f"--cacert={TLS}/server-ca.crt",
           f"--cert={TLS}/client.crt", f"--key={TLS}/client.key"]
MAGIC = b"k8s\x00"
MARK = (9, 10)


def etcd(*args, stdin=None):
    r = subprocess.run([*ETCDCTL, *args], input=stdin, stdout=subprocess.PIPE)
    if r.returncode:
        sys.exit("etcdctl failed, see above. If this was during a write, run check to see the state")
    return r.stdout


def read(key):
    kvs = json.loads(etcd("get", key, "-w", "json")).get("kvs")
    if not kvs:
        sys.exit(f"{key} not found")
    return base64.b64decode(kvs[0]["value"]), int(kvs[0]["mod_revision"])


def varint(b, i):
    n = shift = 0
    while True:
        n |= (b[i] & 0x7F) << shift
        shift += 7
        i += 1
        if not b[i - 1] & 0x80:
            return n, i


def enc(n):
    out = bytearray()
    while n > 0x7F:
        out.append(n & 0x7F | 0x80)
        n >>= 7
    return bytes(out) + bytes([n])


def fields(b):
    """[(field number, payload, raw bytes including the tag)]"""
    out, i = [], 0
    while i < len(b):
        start = i
        tag, i = varint(b, i)
        if tag & 7 == 0:
            val, i = varint(b, i)
        elif tag & 7 == 2:
            n, i = varint(b, i)
            val, i = b[i:i + n], i + n
        else:
            sys.exit(f"unexpected wire type {tag & 7}, stopping")
        if i > len(b):
            sys.exit("truncated object, stopping")
        out.append((tag >> 3, val, b[start:i]))
    return out


def only(fs, num):
    hits = [v for n, v, _ in fs if n == num]
    if len(hits) != 1:
        sys.exit(f"expected field {num} once, found {len(hits)}, stopping")
    return hits[0]


def replace(b, num, new):
    return b"".join(enc(num << 3 | 2) + enc(len(new)) + new if n == num else raw for n, _, raw in fields(b))


def meta(value):
    if not value.startswith(MAGIC):
        sys.exit("not a protobuf object (encrypted or JSON?), stopping")
    unknown = fields(value[4:])
    kind = dict((n, v) for n, v, _ in fields(only(unknown, 1)))
    if (kind.get(1), kind.get(2)) != (b"v1", b"Node"):
        sys.exit(f"not a v1 Node: {kind}")
    return only(fields(only(unknown, 2)), 1)


def with_meta(value, new_meta):
    raw = only(fields(value[4:]), 2)
    return MAGIC + replace(value[4:], 2, replace(raw, 1, new_meta))


def strip(m):
    return b"".join(raw for n, _, raw in fields(m) if n not in MARK)


def describe(value, rev):
    m = fields(meta(value))
    get = lambda num: [v for n, v, _ in m if n == num]
    ts = get(9)
    secs = dict((n, v) for n, v, _ in fields(ts[0])).get(1) if ts else None
    print(f"name:        {get(1)[0].decode()}")
    print(f"uid:         {get(5)[0].decode()}")
    print(f"deletion:    {datetime.datetime.fromtimestamp(secs, datetime.timezone.utc).isoformat() if secs else 'not marked'}")
    print(f"finalizers:  {[f.decode() for f in get(14)]}")
    print(f"etcd rev:    {rev}, {len(value)} bytes")


def swap(key, rev, new):
    q = "".join(f"\\x{c:02x}" for c in new)
    out = etcd("txn", "-i=false", stdin=f'mod("{key}") = "{rev}"\n\nput {key} "{q}"\n\n\n'.encode())
    return out.split()[:1] == [b"SUCCESS"]


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("check", "apply", "undo") or (sys.argv[1] != "check") != (len(sys.argv) == 4):
        sys.exit(__doc__)
    cmd, key = sys.argv[1], f"/registry/minions/{sys.argv[2]}"
    value, rev = read(key)
    describe(value, rev)
    # Taking the object apart and putting it back must give the same bytes.
    if with_meta(value, meta(value)) != value:
        sys.exit("round trip changed the object, stopping")
    if cmd == "check":
        print("round trip:  ok, nothing written")
        return
    if cmd == "apply":
        if strip(meta(value)) == meta(value):
            sys.exit("no deletion mark, nothing to do")
        try:
            fd = os.open(sys.argv[3], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            sys.exit(f"{sys.argv[3]} already exists, nothing written. Pick another name")
        with os.fdopen(fd, "wb") as f:
            f.write(value)
        change = strip
    else:
        with open(sys.argv[3], "rb") as f:
            old = b"".join(raw for n, _, raw in fields(meta(f.read())) if n in MARK)
        change = lambda m: strip(m) + old
    for _ in range(5):
        if swap(key, rev, with_meta(value, change(meta(value)))):
            break
        print("the node changed in the meantime, reading it again")
        value, rev = read(key)
    else:
        sys.exit("gave up after 5 tries, nothing written")
    print("\nwritten, now:")
    describe(*read(key))


if __name__ == "__main__":
    main()
