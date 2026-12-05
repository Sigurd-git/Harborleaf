#!/usr/bin/env bash
# With --control-only, exercise the same service and fixture in an unprivileged container.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 0 || ( $# == 1 && "$1" == --control-only ) ]] || exit 2
bin="${HARBORLEAF_BINARY:-$PWD/dist/linux/harborleaf}"
work=$(mktemp -d)
export XDG_DATA_HOME="$work/data"
mkdir "$work/remote" "$work/mount"
profile="$work/profile.json"
service_pid=
fixture_pid=
cleanup() {
  if mountpoint -q "$work/mount"; then
    if ! sudo -n umount "$work/mount"; then
      echo "Unmount failed. Test session retained in $work." >&2
      return 1
    fi
  fi
  if [[ -n $service_pid ]]; then kill "$service_pid" 2>/dev/null || true; wait "$service_pid" || true; fi
  if [[ -n $fixture_pid ]]; then kill "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" || true; fi
  rm -rf -- "$work"
}
trap cleanup EXIT
printf 'harborleaf fixture\n' > "$work/remote/example.txt"
.venv/bin/python scripts/protocol-fixture.py webdav --anonymous --root "$work/remote" \
  --port 0 --ready "$work/ready.json" --key "$work/unused" >"$work/fixture.log" 2>&1 &
fixture_pid=$!
for ((i=0;i<100;i++)); do
  [[ -s "$work/ready.json" ]] && break
  kill -0 "$fixture_pid"
  sleep .1
done
port=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' "$work/ready.json")
read -r nfs control < <(python3 - <<'PY'
import socket
with socket.socket() as nfs, socket.socket() as control:
    for sock in (nfs, control):
        sock.bind(("127.0.0.1", 0))
    print(nfs.getsockname()[1], control.getsockname()[1])
PY
)
"$bin" init --nfs-port "$nfs" --control-port "$control" "$profile" "http://127.0.0.1:$port/"
"$bin" serve "$profile" >"$work/service.log" 2>&1 &
service_pid=$!
for ((i=0;i<200;i++)); do
  if ! kill -0 "$service_pid"; then cat "$work/service.log" >&2; exit 1; fi
  if "$bin" status "$profile" >"$work/status" 2>/dev/null &&
      python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); sys.exit(not (s["online"] and s["initialized"]))' "$work/status"; then break; fi
  sleep .1
done
python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); assert s["online"] and s["initialized"]' "$work/status"
"$bin" pin "$profile" example.txt
if [[ ${1:-} == --control-only ]]; then
  "$bin" pause "$profile"
  "$bin" status "$profile" | python3 -c 'import json,sys; assert json.load(sys.stdin)["paused"]'
  "$bin" resume "$profile"
else
  sudo -n mount -t nfs -o "vers=3,mountvers=3,proto=tcp,mountproto=tcp,port=$nfs,mountport=$nfs,nolock,nosuid,nodev" 127.0.0.1:/ "$work/mount"
  cmp "$work/remote/example.txt" "$work/mount/example.txt"
  printf 'harborleaf NFS write\n' > "$work/expected"
  cp "$work/expected" "$work/mount/upload.txt"
  for ((i=0;i<200;i++)); do
    cmp -s "$work/expected" "$work/remote/upload.txt" && break
    sleep .1
  done
  cmp "$work/expected" "$work/remote/upload.txt"
  sudo -n umount "$work/mount"
fi
kill "$service_pid"
wait "$service_pid"
service_pid=
echo 'Harborleaf service checks passed'
