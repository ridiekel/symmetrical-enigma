#!/usr/bin/env bash
set -euo pipefail

USER_NAME="claude"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"

# Mount check (see 'ccd'): the host config dir must actually arrive at ~/.claude. If the
# token is missing, the daemon resolved our bind-mount paths on a different filesystem and
# handed us empty directories — stop before generating keys or logging in into nowhere.
if [ -n "${CCD_MOUNT_TOKEN:-}" ]; then
  check_dir="$USER_HOME/.claude"
  check_file="$check_dir/.ccd-mount-check"
  seen="$(cat "$check_file" 2>/dev/null || true)"
  if [ "$seen" != "$CCD_MOUNT_TOKEN" ]; then
    {
      cat <<EOF
ccd: the config directory did not arrive in the container.
  host path : ${CCD_HOST_CONFIG_DIR:-?}
  expected  : $check_file with this run's token
  daemon    : ${CCD_DOCKER_HOST_HINT:-the local socket}

EOF
      # Four different failures end up here; tell them apart, their fixes have nothing in common.
      if ! ls -A "$check_dir" >/dev/null 2>&1 || { [ -e "$check_file" ] && [ ! -r "$check_file" ]; }; then
        cat <<EOF
The directory is mounted, but it cannot be read from inside the container (permission
denied, even as root). The daemon sees the path; something blocks access to it:
  * SELinux (Fedora/RHEL): the content needs a container label, e.g.
      chcon -Rt container_file_t '${CCD_HOST_CONFIG_DIR:-<config dir>}'
  * userns-remap or a network home (NFS root_squash): container root is not root on
    that filesystem. Put the config dir elsewhere with CCD_CONFIG_DIR=<path>.
EOF
      elif [ -n "$seen" ]; then
        cat <<EOF
The directory did arrive, but its token belongs to another run (found '$seen',
expected '$CCD_MOUNT_TOKEN'). Most likely a second 'ccd' started at the same moment
with the same config dir and overwrote the token — just start this one again.
If it keeps happening, the daemon sees a stale *copy* of that path, not the directory
ccd writes to.
EOF
      elif [ -n "$(ls -A "$check_dir" 2>/dev/null)" ]; then
        cat <<EOF
The daemon mounted a directory at that path, but not the one ccd just wrote to: it has
content, yet no token. The daemon resolves the path on a different filesystem that
holds its own (older) copy.
EOF
      else
        cat <<EOF
Bind mounts are resolved by the Docker daemon on *its own* filesystem. This daemon does
not see that path, so it created empty directories instead — login, SSH key and the
working directory would all be wrong.

Fix: make that path available to the daemon at the *same* location.
  * dind sidecar in docker compose: mount the volume that holds it into the dind service
    as well, at the same path as in your own container (e.g. '- <home-volume>:/home/<you>').
  * ccd started *inside* a container that uses the socket of its host or VM: the path
    exists in that container only. Mount the directory from the daemon's side into
    that container at the same path and point CCD_CONFIG_DIR (and CCD_M2_DIR) at it;
    start ccd from a project path that is shared the same way.
  * Docker Desktop (on Linux too, it runs in a VM): add the path under
    Settings > Resources > File sharing.
  * Docker installed as a snap: it is confined and cannot see every host path. Try
    CCD_CONFIG_DIR=\$HOME/claude-docker, or install Docker from docker.com instead.
  * a docker context or DOCKER_HOST pointing at another machine: switch back
    ('docker context use default') or use a path that exists there.
EOF
      fi
    } >&2
    # 78 (EX_CONFIG) tells 'ccd' to add what it knows about the daemon.
    exit 78
  fi
fi

# Where 'ccd' mounted the working directory: its real path on the host (/workdir only as a
# fallback, and for an older ccd that doesn't say).
CCD_WORKDIR="${CCD_WORKDIR:-/workdir}"

# The working directory, same story: 'ccd' sets CCD_HOST_WORKDIR only when the directory
# has content on its side, so an empty mount means the daemon looked somewhere else.
if [ -n "${CCD_HOST_WORKDIR:-}" ]; then
  workdir_err=""
  workdir_ls="$(ls -A "$CCD_WORKDIR" 2>&1)" || workdir_err="$workdir_ls"
  if [ -n "$workdir_err" ] || [ -z "$workdir_ls" ]; then
    # What is mounted there (virtiofs, fuse.sshfs, 9p, ext4, ...): it names the share.
    workdir_mnt="$(awk -v d="$CCD_WORKDIR" '$2 == d { print $3 " from " $1 }' /proc/mounts 2>/dev/null | tail -n 1)"
    {
      cat <<EOF
ccd: the working directory did not arrive in the container.
  host path : $CCD_HOST_WORKDIR
  mounted as: ${workdir_mnt:-?}
  daemon    : ${CCD_DOCKER_HOST_HINT:-the local socket}

EOF
      if [ -n "$workdir_err" ]; then
        cat <<EOF
The directory is mounted, but it cannot be listed from inside the container, even as root:
  $workdir_err
The daemon sees the path; something blocks access to it (SELinux labels, userns-remap,
an NFS home with root_squash, or a VM share that lost its connection to the host —
restart the VM in that case, e.g. 'colima restart').
EOF
      else
        cat <<EOF
It has content where ccd was started, but the Docker daemon mounted an empty directory:
it resolves that path on *its own* filesystem and doesn't find it there.

Fix: start ccd from a path the daemon sees at the same location. When ccd runs inside a
container and the daemon knows the directory under another path, translate it:
  CCD_HOST_PATH_MAP=<path here>=<path at the daemon>
EOF
      fi
    } >&2
    exit 78
  fi
fi

# Optional: map the container user to the host uid/gid so that bind mounts (Linux)
# get the right owner. 'ccd' only sets these on Linux; empty => keep the image uid.
TARGET_UID="${HOST_UID:-}"
TARGET_GID="${HOST_GID:-}"

if [ -n "$TARGET_GID" ] && [ "$TARGET_GID" != "$(id -g "$USER_NAME")" ]; then
  groupmod -o -g "$TARGET_GID" "$USER_NAME"
fi

if [ -n "$TARGET_UID" ] && [ "$TARGET_UID" != "$(id -u "$USER_NAME")" ]; then
  usermod -o -u "$TARGET_UID" "$USER_NAME"
  # Home (incl. ~/.sdkman, …) back to the new owner — but not what is bind-mounted into
  # it (~/.claude, ~/.ssh, ~/.vibe, ~/.m2): those files already belong to the host user,
  # a Maven repository is big enough that a recursive chown on every start would be
  # noticeable, and a shared folder of a VM (Colima, Docker Desktop) may refuse the
  # chown outright ("Operation not permitted" on the root of the share), which used to
  # abort the start.
  prune=()
  while read -r _ mnt _; do
    case "$mnt" in
      "$USER_HOME"/*) prune+=(-o -path "$mnt") ;;
    esac
  done < /proc/mounts
  find "$USER_HOME" \( -false "${prune[@]+"${prune[@]}"}" \) -prune -o \
    -exec chown -h "$TARGET_UID:${TARGET_GID:-$TARGET_UID}" {} +
fi

# Persistent SSH directory (mounted at ~/.ssh by 'ccd'). Set the right owner/permissions
# so SSH accepts the key/known_hosts, and generate a container-owned key once.
SSH_DIR="$USER_HOME/.ssh"
if [ -d "$SSH_DIR" ]; then
  # Not fatal: on a shared folder of a VM the chown can be refused, and ssh then tells
  # what it thinks of the owner itself.
  chown -R "$(id -u "$USER_NAME"):$(id -g "$USER_NAME")" "$SSH_DIR" || true
  chmod 700 "$SSH_DIR" || true
  find "$SSH_DIR" -type f -exec chmod 600 {} + 2>/dev/null || true

  if ! ls "$SSH_DIR"/id_* >/dev/null 2>&1; then
    echo "No SSH key found — generating an ed25519 key once..."
    gosu "$USER_NAME" ssh-keygen -t ed25519 -N "" -f "$SSH_DIR/id_ed25519" -C "claude-code-container" >/dev/null
    echo "Add this public key to GitLab/GitHub (Settings → SSH Keys):"
    echo
    cat "$SSH_DIR/id_ed25519.pub"
    echo
  fi
fi

# Give 'claude' access to a device/socket that belongs to a host group (docker.sock,
# /dev/kvm). We look up the gid of the node and put 'claude' in a group with that gid (the gid
# on the host rarely matches an existing group in the container).
grant_group_access() {
  local node="$1" gid grp
  gid="$(stat -c %g "$node" 2>/dev/null || echo 0)"
  if [ "$gid" != "0" ]; then
    # getent exits non-zero when the gid has no name; under 'set -euo pipefail' that would
    # silently kill the entrypoint before 'exec claude'. '|| true' catches that, so grp
    # simply stays empty and we create the group below.
    grp="$(getent group "$gid" | cut -d: -f1 || true)"
    if [ -z "$grp" ]; then
      grp="host-$(basename "$node" | tr -c 'a-z0-9\n' '-')"
      groupadd -o -g "$gid" "$grp"
    fi
    usermod -aG "$grp" "$USER_NAME"
  else
    # gid 0 / undeterminable (e.g. Docker Desktop): make the node directly accessible. This
    # only changes the container's own copy of the node, not the one on the host.
    chmod 666 "$node" || true
  fi
}

# ---------------------------------------------------------------------------
# VM mode (ccd --dind=vm): dockerd in a QEMU microVM
# ---------------------------------------------------------------------------
# The guest (kernel, initramfs, root disk) comes from the 'ccd-vm' stage in the Dockerfile.
# QEMU runs as 'claude' in this unprivileged container; with /dev/kvm passed in it uses
# hardware virtualisation, otherwise it falls back to (slow) TCG emulation.
#
#   root disk  /opt/ccd-vm/root.qcow2, opened with snapshot=on -> clean root every session
#   data disk  /var/lib/ccd-vm/docker.img (volume claude-vm-data) -> /var/lib/docker
#   workdir    $CCD_WORKDIR shared over 9p and mounted at the same path in the guest (the
#              path travels on the kernel command line), so bind mounts of it work
#   network    QEMU user networking (no NET_ADMIN needed). The Docker API (2375) and the
#              port range the guest hands out for published ports are forwarded to
#              127.0.0.1 here, so testcontainers can reach its containers via localhost.
VM_IMG=/opt/ccd-vm
VM_STATE=/var/lib/ccd-vm
VM_RUN=/run/ccd-vm
VM_PID=""

# Send one line to a QEMU unix socket: the HMP monitor ('hmp', which greets us with a banner
# first) or the guest agent ('qga', JSON, no banner and no reply to guest-shutdown).
vm_send() {
  python3 - "$1" "$2" "$3" <<'PY' >/dev/null 2>&1 || true
import socket, sys, time
kind, path, line = sys.argv[1:4]
s = socket.socket(socket.AF_UNIX)
s.settimeout(5)
s.connect(path)
if kind == "hmp":
    s.recv(4096)
s.sendall((line + "\n").encode())
time.sleep(0.3)
PY
}

# Is the QEMU process still running? Not just 'kill -0': QEMU daemonizes, and a PID 1 that
# doesn't reap adopted children leaves it behind as a zombie, which 'kill -0' still sees.
vm_alive() {
  local st
  st="$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f1)"
  [ -n "$st" ] && [ "$st" != Z ]
}

# Ask the guest agent for a clean poweroff (the data disk gets unmounted properly). Hard
# stop only when the guest doesn't manage that in time.
vm_shutdown() {
  [ -n "$VM_PID" ] || return 0
  local pid="$VM_PID"
  VM_PID=""
  vm_alive "$pid" || return 0
  vm_send qga "$VM_RUN/qga.sock" '{"execute":"guest-shutdown","arguments":{"mode":"powerdown"}}'
  for _ in $(seq 1 "${CCD_VM_SHUTDOWN_TIMEOUT:-30}"); do
    vm_alive "$pid" || return 0
    sleep 1
  done
  echo "The VM did not power off in time; stopping it hard." >&2
  vm_send hmp "$VM_RUN/monitor.sock" quit
  sleep 1
  kill -9 "$pid" 2>/dev/null || true
}

vm_start() {
  local uid gid accel cpu machine qemu console disk ports lo hi fwd extra p cpus mem append timeout

  uid="$(id -u "$USER_NAME")"
  gid="$(id -g "$USER_NAME")"
  mkdir -p "$VM_RUN" "$VM_STATE"
  chown "$uid:$gid" "$VM_RUN" "$VM_STATE"

  if [ -c /dev/kvm ]; then
    grant_group_access /dev/kvm
    accel=kvm
    cpu=host
  else
    accel=tcg
    cpu=max
    echo "Warning: no /dev/kvm — the VM runs under emulation (TCG) and will be slow." >&2
  fi

  case "$(uname -m)" in
    x86_64)  qemu=qemu-system-x86_64;  machine="q35,accel=$accel"; console=ttyS0 ;;
    aarch64) qemu=qemu-system-aarch64; machine="virt,accel=$accel"; console=ttyAMA0 ;;
    *) echo "--dind=vm: unsupported architecture $(uname -m)" >&2; exit 1 ;;
  esac

  # Docker data disk: a sparse raw file in the volume, created and formatted once.
  disk="$VM_STATE/docker.img"
  if [ ! -f "$disk" ]; then
    echo "Creating the VM's Docker disk (${CCD_VM_DISK:-64G}, sparse)..."
    truncate -s "${CCD_VM_DISK:-64G}" "$disk"
    mkfs.ext4 -q -F -L ccd-vm-docker "$disk"
  fi
  chown "$uid:$gid" "$disk"

  # Published ports. The guest kernel's ephemeral range (which dockerd uses for '-p PORT'
  # without a host port, i.e. everything testcontainers publishes) is pinned to this range,
  # and the whole range is forwarded up front — no watcher, no race with the first connect.
  ports="${CCD_VM_PORTS:-30000-30199}"
  lo="${ports%-*}"
  hi="${ports#*-}"
  case "$lo$hi" in
    ''|*[!0-9]*) echo "CCD_VM_PORTS must look like 30000-30199 (got '$ports')." >&2; exit 1 ;;
  esac
  if [ "$lo" -gt "$hi" ]; then
    echo "CCD_VM_PORTS: '$ports' is not a valid range." >&2
    exit 1
  fi
  fwd="hostfwd=tcp:127.0.0.1:2375-:2375"
  for p in $(seq "$lo" "$hi"); do fwd="$fwd,hostfwd=tcp:127.0.0.1:$p-:$p"; done
  # Fixed ports ('-p 8080:80', docker compose) are not in that range: list them in
  # CCD_VM_FORWARD (comma-separated) to forward them as well.
  extra="${CCD_VM_FORWARD:-}"
  for p in ${extra//,/ }; do
    case "$p" in ''|*[!0-9]*) echo "CCD_VM_FORWARD: '$p' is not a port." >&2; exit 1 ;; esac
    if [ "$p" -ge "$lo" ] && [ "$p" -le "$hi" ]; then continue; fi
    [ "$p" = 2375 ] && continue
    fwd="$fwd,hostfwd=tcp:127.0.0.1:$p-:$p"
  done

  cpus="${CCD_VM_CPUS:-$(nproc)}"
  mem="${CCD_VM_MEMORY:-8G}"
  append="root=/dev/vda rootfstype=ext4 modules=ext4,virtio_blk console=$console quiet"
  append="$append sysctl.net.ipv4.ip_local_port_range=\"$lo $hi\""
  # base64 keeps spaces and quotes in the path out of the command line's way.
  append="$append ccd.workdir=$(printf '%s' "$CCD_WORKDIR" | base64 -w0)"

  echo "Starting the Docker VM ($accel, $cpus CPUs, $mem)..."
  rm -f "$VM_RUN/console.log" "$VM_RUN/monitor.sock" "$VM_RUN/qga.sock" "$VM_RUN/qemu.pid"
  if ! gosu "$USER_NAME" "$qemu" \
      -name ccd-vm \
      -machine "$machine" -cpu "$cpu" -smp "$cpus" -m "$mem" \
      -nodefaults -no-user-config -display none \
      -kernel "$VM_IMG/vmlinuz-virt" -initrd "$VM_IMG/initramfs-virt" -append "$append" \
      -drive "if=none,id=root,file=$VM_IMG/root.qcow2,format=qcow2,snapshot=on" \
      -device virtio-blk-pci,drive=root \
      -drive "if=none,id=data,file=$disk,format=raw,discard=unmap" \
      -device virtio-blk-pci,drive=data \
      -netdev "user,id=net0,$fwd" \
      -device virtio-net-pci,netdev=net0,romfile= \
      -fsdev "local,id=workdir,path=${CCD_WORKDIR//,/,,},security_model=none" \
      -device virtio-9p-pci,fsdev=workdir,mount_tag=workdir \
      -device virtio-rng-pci \
      -device virtio-serial-pci \
      -chardev "socket,id=qga,path=$VM_RUN/qga.sock,server=on,wait=off" \
      -device virtserialport,chardev=qga,name=org.qemu.guest_agent.0 \
      -serial "file:$VM_RUN/console.log" \
      -monitor "unix:$VM_RUN/monitor.sock,server,nowait" \
      -pidfile "$VM_RUN/qemu.pid" -daemonize; then
    echo "QEMU failed to start." >&2
    exit 1
  fi
  VM_PID="$(cat "$VM_RUN/qemu.pid")"

  export DOCKER_HOST=tcp://127.0.0.1:2375
  # Published ports are reachable on localhost (forwarded above). testcontainers-python
  # otherwise sees "inside a container + Docker on localhost", concludes DinD and connects
  # to the gateway IP instead, which gets 'connection refused' (Ryuk fails first).
  export TESTCONTAINERS_CONNECTION_MODE="${TESTCONTAINERS_CONNECTION_MODE:-docker_host}"
  export TESTCONTAINERS_HOST_OVERRIDE="${TESTCONTAINERS_HOST_OVERRIDE:-localhost}"
  if [ "$accel" = kvm ]; then timeout="${CCD_VM_TIMEOUT:-120}"; else timeout="${CCD_VM_TIMEOUT:-900}"; fi
  for _ in $(seq 1 "$timeout"); do
    if ! vm_alive "$VM_PID"; then
      echo "The VM stopped during boot. Last console lines:" >&2
      tail -n 30 "$VM_RUN/console.log" >&2 || true
      exit 1
    fi
    # The guest mirrors dockerd's log to the console. A crash there would otherwise only
    # show as a timeout (supervise-daemon keeps restarting it).
    if grep -q -E '^panic:|level=fatal|failed to start daemon' "$VM_RUN/console.log" 2>/dev/null; then
      echo "dockerd in the VM failed to start. Console:" >&2
      grep -E -A 12 '^panic:|level=fatal|failed to start daemon' "$VM_RUN/console.log" | head -n 30 >&2 || true
      echo >&2
      echo "If this is a corrupt image store (e.g. after a hard stop), start over with" >&2
      echo "  docker volume rm claude-vm-data      (on the host; removes the VM's images)" >&2
      vm_shutdown
      exit 1
    fi
    if docker info >/dev/null 2>&1; then
      echo "Docker VM is up (DOCKER_HOST=$DOCKER_HOST, published ports $lo-$hi)."
      return 0
    fi
    sleep 1
  done
  echo "The Docker VM did not come up within ${timeout}s. Last console lines:" >&2
  tail -n 30 "$VM_RUN/console.log" >&2 || true
  vm_shutdown
  exit 1
}

if [ "${CCD_DOCKER_MODE:-}" = "vm" ]; then
  vm_start
fi

# DinD mode: start our own Docker daemon *in* the container (separate from the host Docker).
# 'ccd' then runs the container with --privileged and sets CCD_DOCKER_MODE=dind.
if [ "${CCD_DOCKER_MODE:-}" = "dind" ]; then
  # Create the 'docker' group so the socket gets a group gid that 'claude' can reach.
  getent group docker >/dev/null || groupadd docker
  usermod -aG docker "$USER_NAME"

  echo "Starting the internal Docker daemon (DinD)..."
  mkdir -p /var/lib/docker
  dockerd >/var/log/dockerd.log 2>&1 &

  ready=0
  for _ in $(seq 1 30); do
    if docker info >/dev/null 2>&1; then ready=1; break; fi
    sleep 1
  done
  if [ "$ready" != "1" ]; then
    echo "The internal Docker daemon did not come up within the timeout. Last log lines:" >&2
    tail -n 20 /var/log/dockerd.log >&2 || true
    exit 1
  fi
  echo "Internal Docker daemon is up."
fi

# --prune (DinD or VM): clean up the whole image store (all images, stopped containers,
# build cache, unused volumes) and exit — no Claude session is started.
if [ "${CCD_PRUNE:-}" = "1" ] && [ -n "${CCD_DOCKER_MODE:-}" ]; then
  echo "Cleaning up the ${CCD_DOCKER_MODE} image store..."
  docker system prune -a -f --volumes
  vm_shutdown
  echo "Done."
  exit 0
fi

# DooD over TCP (ccd --docker with DOCKER_HOST=tcp://...): 'ccd' passes the client TLS certs
# as base64 env vars. Write them where the docker CLI and testcontainers look by default
# (~/.docker) and drop the variables so the private key doesn't linger in claude's env.
if [ -n "${CCD_DOCKER_TLS_CA:-}${CCD_DOCKER_TLS_CERT:-}${CCD_DOCKER_TLS_KEY:-}" ]; then
  CERT_DIR="$USER_HOME/.docker"
  install -d -m 700 -o "$USER_NAME" -g "$(id -g "$USER_NAME")" "$CERT_DIR"
  for pair in ca:CCD_DOCKER_TLS_CA cert:CCD_DOCKER_TLS_CERT key:CCD_DOCKER_TLS_KEY; do
    var="${pair#*:}"
    val="${!var:-}"
    [ -n "$val" ] || continue
    printf '%s' "$val" | base64 -d > "$CERT_DIR/${pair%%:*}.pem"
    chmod 600 "$CERT_DIR/${pair%%:*}.pem"
    chown "$USER_NAME:$(id -g "$USER_NAME")" "$CERT_DIR/${pair%%:*}.pem"
  done
  export DOCKER_CERT_PATH="$CERT_DIR"
  unset CCD_DOCKER_TLS_CA CCD_DOCKER_TLS_CERT CCD_DOCKER_TLS_KEY
fi

# Docker socket access: if the host socket is mounted (ccd --docker), make sure 'claude'
# can reach it.
DOCKER_SOCK=/var/run/docker.sock
if [ -S "$DOCKER_SOCK" ]; then
  grant_group_access "$DOCKER_SOCK"
fi

# ---------------------------------------------------------------------------
# Clipboard bridge (image paste)
# ---------------------------------------------------------------------------
# Claude Code reads images off the clipboard by running 'xclip'. There is no clipboard in
# here, so we install a shim that forwards the request over a bind-mounted directory to
# the poller 'ccd' runs on the host (see the clip_* functions there). Installed
# unconditionally: without a bridge the shim just hands over to the real xclip, which is
# exactly what you want when someone passes a DISPLAY into the container instead.
CLIP_BRIDGE="${CCD_CLIP_BRIDGE:-/run/ccd-clipboard}"
# Set when the round trip below fails; the shims then skip the bridge at once instead of
# waiting out their timeout on every paste. A file rather than an environment variable, so
# a 'docker exec' into this container sees it too.
CLIP_BRIDGE_DOWN=/run/ccd-bridge-down
rm -f "$CLIP_BRIDGE_DOWN"
if [ -d "$CLIP_BRIDGE" ]; then
  chown "$(id -u "$USER_NAME"):$(id -g "$USER_NAME")" "$CLIP_BRIDGE" 2>/dev/null || true
  chmod 700 "$CLIP_BRIDGE" 2>/dev/null || true
fi

# Round trip: that the directory exists says nothing. When the Docker daemon doesn't see
# the host path (a VM that doesn't share it), it creates an empty directory of its own and
# mounts that: writable, and nobody on the other side. So ask the poller something, as
# the user the shims run as. Any answer will do (a ccd from before 'ping' existed answers
# with rc 1), and it normally arrives within one poll interval of 100 ms.
if [ -n "${CCD_CLIP_BRIDGE:-}" ] && [ -d "$CLIP_BRIDGE" ]; then
  clip_ping="$CLIP_BRIDGE/ping-$$"
  gosu "$USER_NAME" sh -c 'printf "ping\n" > "$1.op" && : > "$1.req"' sh "$clip_ping" 2>/dev/null || true
  clip_waited=0
  while [ ! -f "$clip_ping.rc" ] && [ "$clip_waited" -lt $(( ${CCD_CLIP_PING_TIMEOUT:-3} * 20 )) ]; do
    sleep 0.05
    clip_waited=$(( clip_waited + 1 ))
  done
  if [ ! -f "$clip_ping.rc" ]; then
    : > "$CLIP_BRIDGE_DOWN"
    {
      echo "Warning: the bridge to the host does not work — pasting images and opening URLs"
      echo "in the host browser are off for this session."
      echo "  in the container : $CLIP_BRIDGE"
      echo "  on the host      : ${CCD_HOST_CLIP_DIR:-unknown}"
      echo "  docker daemon    : ${CCD_DOCKER_HOST_HINT:-unknown}"
      if [ -e "$CLIP_BRIDGE/.alive" ]; then
        echo "The host's files are visible here, but its poller did not answer a request written"
        echo "from the container: most likely it cannot read or remove what this side writes."
      else
        echo "The daemon mounted a different directory than the one ccd watches on the host:"
        echo "that path is not shared with the machine the daemon runs on. Share it (or its"
        echo "parent), set CCD_BRIDGE_DIR to a directory that is shared, or translate the path"
        echo "with CCD_HOST_PATH_MAP."
      fi
    } >&2
  fi
  rm -f "$clip_ping.op" "$clip_ping.req" "$clip_ping.out" "$clip_ping.rc" 2>/dev/null || true
fi

cat > /usr/local/bin/xclip <<'CCD_XCLIP_SHIM'
#!/bin/sh
# ccd clipboard shim — see entrypoint.sh. Handles the image calls Claude Code makes:
#   xclip -selection clipboard -t TARGETS   -o     -> "image/png" when the host has an image
#   xclip -selection clipboard -t image/png -o     -> the bytes on stdout
#   xclip -selection clipboard -t image/png -i FILE-> put FILE on the host clipboard
# Everything else falls through to the real xclip.
BRIDGE="${CCD_CLIP_BRIDGE:-/run/ccd-clipboard}"
REAL=/usr/bin/xclip

fallback() {
  [ -x "$REAL" ] && exec "$REAL" "$@"
  echo "xclip: no clipboard available in this container" >&2
  exit 1
}

# No bridge, or one the entrypoint found dead at startup (see the round trip there).
[ -d "$BRIDGE" ] && [ ! -e /run/ccd-bridge-down ] || fallback "$@"

# Scan the arguments without consuming them, so fallback() can still pass on the original
# command line untouched.
mode=out
target=""
file=""
want=""
for a in "$@"; do
  if [ -n "$want" ]; then
    [ "$want" = t ] && target="$a"
    want=""
    continue
  fi
  case "$a" in
    -t|-target|--target)                   want=t ;;
    -sel|-select|-selection|--selection)   want=s ;;
    -d|-display|--display)                 want=s ;;
    -o|-out|--out)                         mode=out ;;
    -i|-in|--in)                           mode=in ;;
    -*)                                    ;;
    *)                                     file="$a" ;;
  esac
done

case "$mode/$target" in
  out/TARGETS|out/targets) op=targets ;;
  out/image/*)             op=read ;;
  in/image/*)              op=write ;;
  *)                       fallback "$@" ;;
esac

id="$BRIDGE/$$-$(date +%s%N 2>/dev/null || date +%s)"
cleanup() { rm -f "$id.op" "$id.req" "$id.out" "$id.rc" "$id.payload" 2>/dev/null; }
trap 'cleanup; exit 1' INT TERM

if [ "$op" = write ]; then
  if [ -n "$file" ]; then
    cp "$file" "$id.payload" 2>/dev/null || { cleanup; exit 1; }
  else
    cat > "$id.payload" || { cleanup; exit 1; }
  fi
fi

# The .req marker goes last: the poller only starts reading once everything else is
# written, so it can never pick up a half-finished request.
printf '%s\n' "$op" > "$id.op" || { cleanup; exit 1; }
: > "$id.req"

# The host answers within a poll interval (100ms) plus however long its clipboard command
# takes. The timeout is only there so a bridge that died can't hang the session.
waited=0
limit=$(( ${CCD_CLIP_TIMEOUT:-10} * 20 ))
while [ ! -f "$id.rc" ]; do
  waited=$(( waited + 1 ))
  if [ "$waited" -gt "$limit" ]; then
    cleanup
    exit 1
  fi
  sleep 0.05
done

rc="$(cat "$id.rc" 2>/dev/null || echo 1)"
[ "$rc" = 0 ] && [ -s "$id.out" ] && cat "$id.out"
cleanup
exit "$rc"
CCD_XCLIP_SHIM
chmod 0755 /usr/local/bin/xclip

# Open a URL in the *host* browser, over the same bridge (op 'url'; see url_open in 'ccd').
# Only http(s) gets through on the host side; we check here too, for a clear error.
cat > /usr/local/bin/ccd-open-url <<'CCD_OPEN_URL'
#!/bin/sh
# ccd host-browser shim — see entrypoint.sh. Usage: ccd-open-url URL
BRIDGE="${CCD_CLIP_BRIDGE:-/run/ccd-clipboard}"
url="$1"
case "$url" in
  http://?*|https://?*) ;;
  *) echo "ccd-open-url: only http(s) URLs can be opened on the host: $url" >&2; exit 1 ;;
esac
if [ ! -d "$BRIDGE" ] || [ -e /run/ccd-bridge-down ]; then
  echo "ccd-open-url: no bridge to the host — open this URL yourself: $url" >&2
  exit 1
fi

id="$BRIDGE/$$-$(date +%s%N 2>/dev/null || date +%s)"
cleanup() { rm -f "$id.op" "$id.req" "$id.out" "$id.rc" "$id.payload" 2>/dev/null; }
trap 'cleanup; exit 1' INT TERM

printf '%s\n' "$url" > "$id.payload" || { cleanup; exit 1; }
printf 'url\n' > "$id.op" || { cleanup; exit 1; }
: > "$id.req"

waited=0
limit=$(( ${CCD_CLIP_TIMEOUT:-10} * 20 ))
while [ ! -f "$id.rc" ]; do
  waited=$(( waited + 1 ))
  if [ "$waited" -gt "$limit" ]; then
    cleanup
    echo "ccd-open-url: the host did not answer — open this URL yourself: $url" >&2
    exit 1
  fi
  sleep 0.05
done

rc="$(cat "$id.rc" 2>/dev/null || echo 1)"
cleanup
[ "$rc" = 0 ] || echo "ccd-open-url: the host could not open the URL — open it yourself: $url" >&2
exit "$rc"
CCD_OPEN_URL
chmod 0755 /usr/local/bin/ccd-open-url

# Vibe's terminal UI (vibe-rs) doesn't look at $BROWSER: it runs 'xdg-open URL' itself.
# This shim sits in front of the real xdg-open (if any) on PATH and sends a single http(s)
# URL to the host — but only when the entrypoint switched that on for this session (see
# CCD_OPEN_URL_VIA_HOST below). Everything else goes to the real xdg-open, or fails, after
# which Vibe shows the URL to copy.
cat > /usr/local/bin/xdg-open <<'CCD_XDG_OPEN'
#!/bin/sh
# ccd xdg-open shim — see entrypoint.sh.
if [ "${CCD_OPEN_URL_VIA_HOST:-}" = 1 ] && [ $# -eq 1 ]; then
  case "$1" in
    http://?*|https://?*) exec /usr/local/bin/ccd-open-url "$1" ;;
  esac
fi
[ -x /usr/bin/xdg-open ] && exec /usr/bin/xdg-open "$@"
echo "xdg-open: no browser available in this container: $*" >&2
exit 1
CCD_XDG_OPEN
chmod 0755 /usr/local/bin/xdg-open

# Which agent to start: Claude Code by default, Mistral Vibe when ccd was invoked as 'vibed'
# (it passes CCD_AGENT=vibe). A whitelist, not "run whatever the variable says".
case "${CCD_AGENT:-claude}" in
  claude) AGENT_CMD=claude ;;
  vibe)   AGENT_CMD=vibe ;;
  *)      echo "ccd: unknown CCD_AGENT '${CCD_AGENT}' (expected 'claude' or 'vibe')." >&2
          exit 1 ;;
esac

# Vibe signs in by opening a URL: its terminal UI through 'xdg-open' (the shim above), its
# Python side through the webbrowser module, which honours $BROWSER. Only when ccd found a
# way to open URLs on the host (CCD_BROWSER_BRIDGE), and only for Vibe (whose sign-in polls Mistral, so no callback has to reach the container):
# whether Claude Code's /login would survive a host browser — an OAuth redirect to
# localhost lands on the host, not here — is untested, so its current flow stays as is.
if [ "$AGENT_CMD" = vibe ] && [ "${CCD_BROWSER_BRIDGE:-}" = 1 ] && [ -z "${BROWSER:-}" ]; then
  export BROWSER=/usr/local/bin/ccd-open-url
fi
if [ "$AGENT_CMD" = vibe ] && [ "${CCD_BROWSER_BRIDGE:-}" = 1 ]; then
  export CCD_OPEN_URL_VIA_HOST=1
fi

# Drop privileges to 'claude' and start the agent
# (login shell so SDKMAN/Java/Maven are on PATH)
if [ -z "$VM_PID" ]; then
  exec gosu "$USER_NAME" bash -lc 'exec "$0" "$@"' "$AGENT_CMD" "$@"
fi

# VM mode: we can't exec, because the VM has to be shut down cleanly once the agent exits.
# The agent runs as a background child (with stdin passed through explicitly — a
# non-interactive shell would give it /dev/null otherwise) in the same, foreground process
# group, so the TTY behaves exactly as with exec. 'wait' returns early whenever a trapped
# signal arrives, hence the loop.
gosu "$USER_NAME" bash -lc 'exec "$0" "$@"' "$AGENT_CMD" "$@" <&0 &
CHILD=$!
trap 'kill -TERM "$CHILD" 2>/dev/null || true' TERM HUP
trap ':' INT   # Ctrl+C is the agent's to handle; we just mustn't die from it
rc=0
while :; do
  wait "$CHILD" && rc=0 || rc=$?
  kill -0 "$CHILD" 2>/dev/null || break
done
vm_shutdown
exit "$rc"
