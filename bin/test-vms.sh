#!/usr/bin/env bash
# Creates / destroys the nested vt-* VMs virtui is developed against, on qemu:///system but for one:
#   vt-ubuntu  Ubuntu 26.04 cloud image, UEFI + Secure Boot, TPM 2.0, virtiofs share ~/vt-share,
#              a shareable raw disk, a CD-ROM holding the cloud-init seed,
#              a free-page-reporting balloon (1 of 4 GiB),
#              qemu-guest-agent, stress-ng, `memramp` (a repeatable memory load), a swap file;
#              user dev / password dev plus your key.
#   vt-fedora  Fedora 45 Cloud Base: btrfs root, SELinux enforcing, a discard=unmap disk,
#              a free-page-reporting balloon (2 of 4 GiB), qemu-guest-agent, memramp;
#              user dev / password dev plus your key.
#   vt-bios    legacy BIOS, no OS, no agent; sits at "No bootable device".
#   vt-session  the vt-fedora guest (1 of 2 GiB) on your own libvirt, qemu:///session, with user-mode
#              networking: no address on the host, so no ssh.
# The base images are downloaded once into the default pool and kept on `down`; vt-session's copy of
# its base is in ~/.local/share/libvirt/images and goes with it.
# Touches nothing outside the vt- prefix.
set -euo pipefail
export LIBVIRT_DEFAULT_URI=qemu:///system

POOL=default
RELEASE=resolute
BASE=vt-base-${RELEASE}.img
IMG_URL=https://cloud-images.ubuntu.com/${RELEASE}/current
IMG_FILE=${RELEASE}-server-cloudimg-amd64.img
# Debian's ubuntu-keyring 2023.11.28.1-0.2 has it, as Ubuntu installs it in
# /usr/share/keyrings; bundled, since Fedora packages no copy. Signing key D2EB4462…7DB87C81,
# the same on keyserver.ubuntu.com.
KEYRING=$(dirname "${BASH_SOURCE[0]}")/keys/ubuntu-cloudimage-keyring.gpg
FEDORA=45
FEDORA_COMPOSE=${FEDORA}-1.4
FEDORA_BASE=vt-base-fedora${FEDORA}.qcow2
FEDORA_URL=https://dl.fedoraproject.org/pub/fedora/linux/releases/${FEDORA}/Cloud/x86_64/images
FEDORA_FILE=Fedora-Cloud-Base-Generic-${FEDORA_COMPOSE}.x86_64.qcow2
FEDORA_SUMS=Fedora-Cloud-${FEDORA_COMPOSE}-x86_64-CHECKSUM
SHARE=$HOME/vt-share

defined() { virsh -q dominfo "$1" >/dev/null 2>&1; }
lease()   { virsh -q domifaddr "$1" --source lease 2>/dev/null | awk '{print $4}' | cut -d/ -f1; }
# A distro's osinfo-db lags the releases (design/research.md R_osinfo_db), and by how much
# depends on the host: the newest id it has for $1, e.g. fedora43.
osinfo()  { osinfo-query os --fields short-id | grep -oE "^ *$1[0-9.]+ *\$" | tr -d ' ' | sort -V | tail -1; }

# A fresh libvirt has no pool until virt-manager's first launch makes one.
ensure_pool() {
  virsh -q pool-info "$POOL" >/dev/null 2>&1 && return
  virsh -q pool-define-as "$POOL" dir --target /var/lib/libvirt/images
  virsh -q pool-build "$POOL"
  virsh -q pool-start "$POOL"
  virsh -q pool-autostart "$POOL"
}

fetch_base() {
  virsh -q vol-info "$BASE" --pool "$POOL" >/dev/null 2>&1 && return
  read -rp "Download ${IMG_URL}/${IMG_FILE} (~600 MB)? [y/N] " ok
  [[ $ok == y ]] || exit 1
  local tmp; tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/SHA256SUMS"     "$IMG_URL/SHA256SUMS"
  curl -fsSL -o "$tmp/SHA256SUMS.gpg" "$IMG_URL/SHA256SUMS.gpg"
  gpgv --keyring "$KEYRING" "$tmp/SHA256SUMS.gpg" "$tmp/SHA256SUMS"
  curl -fL   -o "$tmp/$IMG_FILE"      "$IMG_URL/$IMG_FILE"
  (cd "$tmp" && grep " \*\?$IMG_FILE\$" SHA256SUMS | sha256sum -c -)
  virsh -q vol-create-as "$POOL" "$BASE" 0 --format qcow2
  virsh -q vol-upload "$BASE" "$tmp/$IMG_FILE" --pool "$POOL"
  rm -rf "$tmp"
}

# No distro on this host packages Fedora's key (distribution-gpg-keys would, but is not
# installed), so it comes over HTTPS from fedoraproject.org: the same trust as the image.
fetch_fedora() {
  virsh -q vol-info "$FEDORA_BASE" --pool "$POOL" >/dev/null 2>&1 && return
  read -rp "Download ${FEDORA_URL}/${FEDORA_FILE} (~550 MB)? [y/N] " ok
  [[ $ok == y ]] || exit 1
  local tmp; tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/fedora.gpg" https://fedoraproject.org/fedora.gpg
  gpg --dearmor < "$tmp/fedora.gpg" > "$tmp/fedora.kbx"
  curl -fsSL -o "$tmp/$FEDORA_SUMS" "$FEDORA_URL/$FEDORA_SUMS"
  gpgv --keyring "$tmp/fedora.kbx" "$tmp/$FEDORA_SUMS"
  curl -fL   -o "$tmp/$FEDORA_FILE" "$FEDORA_URL/$FEDORA_FILE"
  (cd "$tmp" && grep "^SHA256 ($FEDORA_FILE)" "$FEDORA_SUMS" | sha256sum -c -)
  virsh -q vol-create-as "$POOL" "$FEDORA_BASE" 0 --format qcow2
  virsh -q vol-upload "$FEDORA_BASE" "$tmp/$FEDORA_FILE" --pool "$POOL"
  rm -rf "$tmp"
}

# @param $1 the guest's hostname, vt-ubuntu or vt-fedora
user_data() {
  cat <<EOF
#cloud-config
hostname: $1
users:
  - name: dev
    plain_text_passwd: dev
    lock_passwd: false
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(cat "$HOME/.ssh/id_ed25519.pub")
ssh_pwauth: true
packages: [qemu-guest-agent, stress-ng]
swap: { filename: /swapfile, size: 1G }
write_files:
  # A repeatable memory load. stress-ng --vm sizes itself to what is free when it starts, so on a
  # ballooned guest it never holds what it was asked for.
  - path: /usr/local/bin/memramp
    permissions: '0755'
    content: |
      #!/usr/bin/env python3
      """memramp MIB [MIB_PER_S [HOLD_S]]: touch MIB of RAM at MIB_PER_S, hold it, then exit."""
      import sys, time
      target = int(sys.argv[1])
      rate = int(sys.argv[2]) if len(sys.argv) > 2 else 200
      hold = int(sys.argv[3]) if len(sys.argv) > 3 else 60
      chunks = []
      while len(chunks) < target:
          chunks.append(bytearray(1 << 20))   # zero-filled, so every page is touched
          if len(chunks) % rate == 0:
              time.sleep(1)
      time.sleep(hold)
runcmd:
  - [systemctl, enable, --now, qemu-guest-agent]
  # The first boot has grown / to the disk already; from the next one on cloud-init leaves it,
  # so the room a disk image resize adds waits for virtui's M → Grow root filesystem.
  - [sh, -c, 'printf "growpart: {mode: \"off\"}\nresize_rootfs: false\n" > /etc/cloud/cloud.cfg.d/99-no-growpart.cfg']
EOF
}

# The NoCloud seed stays in the CD-ROM for good. virt-install's own --cloud-init attaches it for
# the first boot only, which shim's first-boot reset turns into a shutdown, so the guest comes up
# seedless (design/research.md R_uefi_cloud_image_first_boot). cloud-init runs once per
# instance-id, so a seed left in place is harmless.
# @param $1 the guest's hostname
# @param $2 the seed's volume name
make_seed() {
  local dir; dir=$(mktemp -d)
  user_data "$1" > "$dir/user-data"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$1" "$1" > "$dir/meta-data"
  xorrisofs -quiet -output "$dir/seed.iso" -volid CIDATA -joliet -rock \
            "$dir/user-data" "$dir/meta-data"
  virsh -q vol-create-as "$POOL" "$2" "$(stat -c %s "$dir/seed.iso")" --format raw
  virsh -q vol-upload "$2" "$dir/seed.iso" --pool "$POOL"
  rm -rf "$dir"
}

up_ubuntu() {
  defined vt-ubuntu && return
  mkdir -p "$SHARE"
  virsh -q vol-create-as "$POOL" vt-ubuntu.qcow2 12G --format qcow2 \
        --backing-vol "$BASE" --backing-vol-format qcow2
  virsh -q vol-create-as "$POOL" vt-shared.raw 1G --format raw
  make_seed vt-ubuntu vt-seed.iso
  virt-install --name vt-ubuntu --osinfo "$(osinfo ubuntu)" \
    --memory memory=4096,currentMemory=1024 --vcpus 2 \
    --boot uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=yes \
    --tpm emulator,model=tpm-crb,backend.version=2.0 \
    --memorybacking source.type=memfd,access.mode=shared \
    --filesystem "$SHARE",share,driver.type=virtiofs \
    --disk vol=$POOL/vt-ubuntu.qcow2,bus=virtio \
    --disk vol=$POOL/vt-shared.raw,bus=virtio,shareable=on,cache=none \
    --disk vol=$POOL/vt-seed.iso,device=cdrom,bus=sata \
    --memballoon virtio,freePageReporting=on \
    --channel unix,target.type=virtio,target.name=org.qemu.guest_agent.0 \
    --network network=default,model=virtio \
    --graphics spice --import --noautoconsole
}

up_fedora() {
  defined vt-fedora && return
  virsh -q vol-create-as "$POOL" vt-fedora.qcow2 12G --format qcow2 \
        --backing-vol "$FEDORA_BASE" --backing-vol-format qcow2
  make_seed vt-fedora vt-fedora-seed.iso
  virt-install --name vt-fedora --osinfo "$(osinfo fedora)" \
    --memory memory=4096,currentMemory=2048 --vcpus 2 \
    --disk vol=$POOL/vt-fedora.qcow2,bus=virtio,discard=unmap \
    --disk vol=$POOL/vt-fedora-seed.iso,device=cdrom,bus=sata \
    --memballoon virtio,freePageReporting=on \
    --channel unix,target.type=virtio,target.name=org.qemu.guest_agent.0 \
    --network network=default,model=virtio \
    --graphics spice --import --noautoconsole
}

up_session() {
  local s=(virsh -q -c qemu:///session) dir=${XDG_DATA_HOME:-$HOME/.local/share}/libvirt/images seed
  "${s[@]}" dominfo vt-session >/dev/null 2>&1 && return
  mkdir -p "$dir"
  virsh -q vol-download "$FEDORA_BASE" "$dir/vt-session.qcow2" --pool "$POOL"
  seed=$(mktemp -d)
  user_data vt-session > "$seed/user-data"
  printf 'instance-id: vt-session\nlocal-hostname: vt-session\n' > "$seed/meta-data"
  xorrisofs -quiet -output "$dir/vt-session-seed.iso" -volid CIDATA -joliet -rock \
            "$seed/user-data" "$seed/meta-data"
  rm -rf "$seed"
  virt-install --connect qemu:///session --name vt-session --osinfo "$(osinfo fedora)" \
    --memory memory=2048,currentMemory=1024 --vcpus 2 \
    --disk "$dir/vt-session.qcow2",bus=virtio \
    --disk "$dir/vt-session-seed.iso",device=cdrom,bus=sata \
    --memballoon virtio \
    --channel unix,target.type=virtio,target.name=org.qemu.guest_agent.0 \
    --network user,model=virtio \
    --graphics spice --import --noautoconsole
}

up_bios() {
  defined vt-bios && return
  virsh -q vol-create-as "$POOL" vt-bios.qcow2 64M --format qcow2
  virt-install --name vt-bios --osinfo detect=off,require=off \
    --memory 256 --vcpus 1 --boot hd \
    --disk vol=$POOL/vt-bios.qcow2,bus=sata \
    --network network=default --graphics vnc --import --noautoconsole
}

# The health check's address fix leaves a DHCP reservation behind in `default`, by the VM's MAC.
# @param $1 the domain
unreserve() {
  local mac host
  for mac in $(virsh -q domiflist "$1" | awk '{print $5}'); do
    virsh -q net-dumpxml default | grep -o "<host mac='$mac'[^>]*/>" | while read -r host; do
      virsh -q net-update default delete ip-dhcp-host "$host" --live --config
    done
  done
}

down() {
  for d in vt-ubuntu vt-fedora vt-bios; do
    defined "$d" || continue
    unreserve "$d"
    virsh -q destroy "$d" 2>/dev/null || true
    virsh -q undefine "$d" --nvram --tpm --remove-all-storage
  done
  if virsh -q -c qemu:///session dominfo vt-session >/dev/null 2>&1; then
    virsh -q -c qemu:///session destroy vt-session 2>/dev/null || true
    virsh -q -c qemu:///session undefine vt-session --nvram --tpm
    rm -f "${XDG_DATA_HOME:-$HOME/.local/share}/libvirt/images"/vt-session{.qcow2,-seed.iso}
  fi
  for v in vt-shared.raw vt-seed.iso vt-fedora-seed.iso; do
    virsh -q vol-delete "$v" --pool "$POOL" 2>/dev/null || true
  done
}

case ${1:-} in
  up)   virsh -q net-start default 2>/dev/null || true; ensure_pool; fetch_base; fetch_fedora
        up_ubuntu; up_fedora; up_bios; up_session
        for d in vt-ubuntu vt-fedora; do
          for _ in {1..60}; do [[ -n $(lease $d) ]] && break; sleep 2; done
          echo "$d: ssh dev@$(lease $d)  (cloud-init needs another minute or two on first boot)"
        done ;;
  down) down ;;
  *)    echo "usage: $0 up|down" >&2; exit 2 ;;
esac
