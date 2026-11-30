# nvidia-gpu-hotswitch

Hot-switch an NVIDIA laptop dGPU between the **host nvidia driver** and **vfio-pci** for virtual machine passthrough — without rebuilding initramfs, changing kernel command line, or rebooting.

[中文说明](README.zh-CN.md)

It also supports switching the dGPU to **D3cold** (power rail off) when you do not need it, and bringing it back later.

Tested on a muxless MSI GF66 laptop with an NVIDIA RTX 3050 Mobile, Intel Tiger Lake iGPU, Fedora 44, kernel 7.x, and niri 26.04. The same approach applies to other muxless Optimus laptops.

## Features

- Runtime `nvidia` ↔ `vfio-pci` switching via `driver_override` and sysfs `bind`/`unbind`
- No initramfs rebuild, no `modprobe.d`/`dracut`/`grubby` changes
- Checks QEMU, IOMMU isolation, and open GPU device fds before touching the GPU
- Refuses to switch while processes still use the dGPU; optionally terminates ordinary holders
- FLR reset when returning to the host, with `remove` + `rescan` fallback
- Power saving: unbind and let the GPU reach `D3cold`, or remove it from the PCI bus
- `status` avoids `nvidia-smi` by default so it does not wake a suspended GPU
- Optional libvirt hook: automatically switch on VM start/stop

## Requirements

- Linux with IOMMU enabled (`intel_iommu=on` or `amd_iommu=on`, plus `iommu=pt` recommended)
- NVIDIA proprietary driver installed
- A muxless laptop: the iGPU drives the display, the dGPU has no display outputs
- The dGPU should be alone in its IOMMU group. Check:
  ```bash
  for g in /sys/kernel/iommu_groups/*; do
      if ls "$g/devices" | grep -q '0000:01:00.0'; then
          echo "group $(basename "$g")"
          ls -l "$g/devices"
      fi
  done
  ```
- `vfio-pci`, `libvirt`/`qemu` optional for VM use
- Secure Boot disabled, or NVIDIA modules signed and trusted

> This is not for single-GPU desktops or laptops where the dGPU drives the internal panel. Unbinding the only display GPU will kill the desktop.

## Install

```bash
git clone https://github.com/SavingPot/nvidia-gpu-hotswitch.git
cd nvidia-gpu-hotswitch

# Run from the repository
sudo ./gpu-hotswitch.sh status

# Or install system-wide
sudo install -m 0755 gpu-hotswitch.sh /usr/local/sbin/gpu-hotswitch
```

The script auto-detects the first NVIDIA display/3D controller via sysfs. Override it if needed:

```bash
sudo GPU_PCI=0000:01:00.0 ./gpu-hotswitch.sh status
```

## Quick start

```bash
# Inspect the current state without waking the GPU
sudo ./gpu-hotswitch.sh status

# Bind the dGPU to vfio-pci and start libvirt domain "win11"
sudo ./gpu-hotswitch.sh to-vfio --vm win11

# After Windows is shut down, return the GPU to the host
sudo ./gpu-hotswitch.sh to-host

# Or keep it powered off for battery life
sudo ./gpu-hotswitch.sh power-off
./gpu-hotswitch.sh status          # expect: D3cold / suspended
sudo ./gpu-hotswitch.sh power-on   # alias of to-host
```

## State model

```text
                     power-off
       nvidia host ─────────────► no driver / D3cold
            ▲                          │
            │ power-on (= to-host)     │ to-vfio
            │                          ▼
            └──────────────────── vfio-pci
                                       │
                                   to-host
                                       │
                                       ▼
                                  nvidia host
```

`to-vfio` powers the GPU from `D3cold` to `D0`; binding `vfio-pci` and starting a VM require the device to be on. If you only want battery savings, stay in the `power-off` state.

## Usage

| Goal | Command |
| --- | --- |
| Show state without waking the GPU | `sudo ./gpu-hotswitch.sh status` |
| Bind to vfio-pci and start a VM | `sudo ./gpu-hotswitch.sh to-vfio --vm win11` |
| Bind to vfio-pci only | `sudo ./gpu-hotswitch.sh to-vfio` |
| Return to host nvidia driver | `sudo ./gpu-hotswitch.sh to-host` |
| Power the dGPU off (D3cold) | `sudo ./gpu-hotswitch.sh power-off` |
| Remove the dGPU from the PCI bus | `sudo ./gpu-hotswitch.sh power-off --remove` |
| Restore after power-off | `sudo ./gpu-hotswitch.sh power-on` |

### Options

| Option | Meaning |
| --- | --- |
| `--vm NAME` | Start this libvirt domain after binding vfio-pci |
| `--kill-holders` | Terminate ordinary processes still using the dGPU (SIGTERM, then SIGKILL) |
| `--no-unload` | Do not try to unload nvidia modules during `to-vfio` |
| `--remove` | `power-off`: remove the device from the PCI bus |
| `--wake` | `status`: call `nvidia-smi` (this wakes the GPU) |
| `--force` | Allow a non-isolated IOMMU group (not recommended) |
| `--dry-run` | Print actions without changing anything |
| `-q`, `--quiet` | Log only; useful for libvirt hooks |

### Environment variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `GPU_PCI` | auto-detected | PCI address, e.g. `0000:01:00.0` |
| `GPU_USER` | `SUDO_USER` or first `/run/user/*/bus` owner | User whose `systemctl --user` services (sunshine) are stopped/started |
| `EXTRA_SERVICES` | `penguin-burnerd` | Space-separated extra system services that may hold the GPU |
| `LOG_FILE` | `/var/log/gpu-hotswitch.log` | Log path |

## Virtual machine setup

Add the GPU as a PCI hostdev. `managed='no'` is recommended when this script binds `vfio-pci` itself:

```xml
<hostdev mode='subsystem' type='pci' managed='no'>
  <source>
    <address domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
  </source>
  <rom bar='on'/>
</hostdev>
```

`managed='yes'` also works in many setups, but if libvirt complains that the device is busy or cannot detach it, use `managed='no'`.

If the guest driver reports **Code 43**, try adding:

```xml
<features>
  <hyperv>
    <vendor_id state='on' value='1234567890ab'/>
  </hyperv>
  <kvm>
    <hidden state='on'/>
  </kvm>
</features>
```

Most recent NVIDIA drivers do not need this.

## Optional: libvirt automatic switching

Install the script and the hook:

```bash
sudo install -m 0755 gpu-hotswitch.sh /usr/local/sbin/gpu-hotswitch
sudo install -m 0755 qemu-hook.example /etc/libvirt/hooks/qemu
sudo sed -i 's/^DOMAIN_NAME=.*/DOMAIN_NAME="win11"/' /etc/libvirt/hooks/qemu
sudo systemctl restart libvirtd
```

The hook switches to vfio-pci in the `prepare` phase and back to the host in the `release` phase. If switching fails, libvirt refuses to start the VM instead of handing over a GPU that is still in use.

## Power saving

`power-off` does roughly this:

1. Refuse to run if a QEMU VM is running
2. Stop optional holders (`EXTRA_SERVICES`, `nvidia-powerd`, `nvidia-persistenced`, user `sunshine`)
3. Scan `/proc/<pid>/fd` for open dGPU nodes; abort if anything still holds it
4. Disable persistence mode (`nvidia-smi -pm 0`)
5. Unbind nvidia and try to unload its modules
6. Write `driver_override=none` so udev does not bind nvidia again
7. Put the GPU and its parent PCIe port into `power/control=auto`
8. Wait for `power_state` to become `D3cold`

PCI power states:

| State | Meaning |
| --- | --- |
| `D0` | Active |
| `D3hot` | Low power, rail still on |
| `D3cold` | Rail off; lowest power |

If the GPU stops at `D3hot` or `D0`, the platform may not allow the parent PCIe port to suspend. Try:

```bash
sudo ./gpu-hotswitch.sh power-off --remove
```

Restore with `power-on` (it rescans the PCI bus). If even `--remove` does not reduce power draw, disable the dGPU in firmware (often called "iGPU only" or "Discrete Graphics"). That fully powers it off but requires a reboot and prevents passthrough until re-enabled.

### Do not use nvidia-smi to check

`nvidia-smi` powers a `D3cold` GPU back to `D0`. `status` reads sysfs instead. Use `status --wake` only when you explicitly want to query the driver.

## How it works

- `driver_override` forces the next PCI probe to use `vfio-pci`.
- `echo <pci> > /sys/bus/pci/drivers/nvidia/unbind` releases the device from nvidia.
- `echo <pci> > /sys/bus/pci/drivers/vfio-pci/bind` hands it to vfio-pci.
- Returning to the host clears the override, performs an FLR (`reset`), and binds nvidia again.
- If FLR fails, the script removes the device and rescans the PCI bus.
- Power saving relies on PCI runtime PM: no open device fds, persistence off, and the parent port allowed to suspend.

No initramfs or bootloader changes are involved.

## Safety and limitations

- Requires an isolated IOMMU group. Do not pass `--force` on a group shared with other devices.
- The script refuses to switch if it sees open `/dev/nvidia*` or the GPU's DRM nodes. This is a point-in-time check; do not start a game/CUDA job immediately after it passes.
- `--kill-holders` refuses to kill desktop-session processes.
- A wedged NVIDIA laptop GPU may still require a reboot after a failed reset. Use `virsh shutdown`, not `destroy`, before switching back.
- Host PRIME render offload (`__NV_PRIME_RENDER_OFFLOAD=1`) may not work while the compositor is configured to ignore the dGPU. NVENC, CUDA and compute use cases are unaffected.
- No GPU audio function is handled. If your GPU exposes an audio function, add it to the VM too.
- niri users: add this to `~/.config/niri/config.kdl` and log out/in once so niri never opens the dGPU:
  ```kdl
  debug {
      ignore-drm-device "/dev/dri/by-path/pci-0000:01:00.0-render"
  }
  ```
  Replace the PCI address if yours differs. Other compositors may need their own GPU exclusion or a logout before switching.

## Troubleshooting

```bash
# Driver and IOMMU group
lspci -nnk -s 01:00.0          # note: lspci can wake a D3cold GPU
cat /sys/bus/pci/devices/0000:01:00.0/driver_override

# Holders
sudo ./gpu-hotswitch.sh status

# Kernel messages
sudo dmesg | tail -50

# Hook / script logs
sudo journalctl -u libvirtd -n 100 --no-pager
sudo tail -50 /var/log/gpu-hotswitch.log
```

### `vfio-pci/bind: No such file or directory`

`vfio-pci` did not load. `modprobe` takes only the first argument as a module name, so this is wrong:

```bash
modprobe vfio vfio_iommu_type1 vfio-pci    # incorrect
```

Load them one at a time:

```bash
sudo modprobe vfio
sudo modprobe vfio_iommu_type1
sudo modprobe vfio-pci
ls /sys/bus/pci/drivers/vfio-pci/          # should contain bind/unbind
```

### `bind: Device or resource busy` (EBUSY)

Usually not a failure. If `driver_override` already contains `vfio-pci`, loading `vfio-pci` auto-binds the device, and the explicit `bind` returns `EBUSY`. Check:

```bash
lspci -nnk -s 01:00.0 | grep 'Kernel driver'
ls -l /dev/vfio/15
```

If the driver is `vfio-pci` and `/dev/vfio/15` exists, the switch succeeded. The script already handles this case.

### GPU stays at D0 after `power-off`

Check the parent port:

```bash
cat /sys/bus/pci/devices/0000:00:01.0/power/control
cat /sys/bus/pci/devices/0000:01:00.0/power_state
```

The script sets both the GPU and its parent port to `auto`. If the platform still refuses to suspend, use `power-off --remove`; if that fails too, disable the dGPU in firmware.

### niri refuses to release the GPU

Make sure `ignore-drm-device` is in the niri config and that you have logged out and back in once. A reload can remove the output device but leave renderer fds behind.

## Uninstall

```bash
sudo rm -f /usr/local/sbin/gpu-hotswitch
sudo rm -f /etc/libvirt/hooks/qemu
sudo systemctl restart libvirtd
```

Remove the `ignore-drm-device` block from your compositor config if you added it, then log out/in.

## License

MIT
