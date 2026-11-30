# nvidia-gpu-hotswitch

在 **宿主机 nvidia 驱动** 和 **vfio-pci（虚拟机直通）** 之间热切换笔记本独显，不需要重建 initramfs、修改内核参数或重启。

也支持把独显切到 `D3cold` 省电，需要时再唤醒。

[English README](README.md)

## 适用环境

- Linux，已开启 IOMMU（`intel_iommu=on` / `amd_iommu=on`）
- NVIDIA 闭源驱动
- **muxless** 笔记本：核显负责显示，独显没有显示输出
- 独显单独位于一个 IOMMU group
- 可选：libvirt / QEMU

> 单显卡台式机、或独显直接驱动内屏的机器不要用：解绑独显会让桌面黑屏。

## 安装

```bash
git clone https://github.com/SavingPot/nvidia-gpu-hotswitch.git
cd nvidia-gpu-hotswitch

# 直接在仓库里运行
sudo ./gpu-hotswitch.sh status

# 或安装到系统
sudo install -m 0755 gpu-hotswitch.sh /usr/local/sbin/gpu-hotswitch
```

脚本会通过 sysfs 自动查找 NVIDIA 显示/3D controller。也可以手动指定：

```bash
sudo GPU_PCI=0000:01:00.0 ./gpu-hotswitch.sh status
```

## 常用命令

```bash
# 查看状态（默认不调用 nvidia-smi，不会唤醒 D3cold 的 GPU）
sudo ./gpu-hotswitch.sh status

# 绑定 vfio-pci 并启动 libvirt 虚拟机 win11
sudo ./gpu-hotswitch.sh to-vfio --vm win11

# 只绑定 vfio-pci，不启动虚拟机
sudo ./gpu-hotswitch.sh to-vfio
virsh -c qemu:///system start win11

# 虚拟机正常关机后，恢复宿主机 nvidia
sudo ./gpu-hotswitch.sh to-host

# 暂时不用独显，彻底省电
sudo ./gpu-hotswitch.sh power-off
./gpu-hotswitch.sh status          # 期望：D3cold / suspended

# 从省电状态恢复
sudo ./gpu-hotswitch.sh power-on   # 等价于 to-host
```

`power-off` 如果只到 `D3hot`/`D0`，可以进一步：

```bash
sudo ./gpu-hotswitch.sh power-off --remove
```

`power-on` 会自动 rescan。若仍然不能断电，只能在 BIOS 里关闭独显（需要重启，且之后不能直通）。

## 状态关系

```text
                     power-off
       nvidia 宿主 ─────────────► 无驱动 / D3cold
            ▲                          │
            │ power-on（= to-host）    │ to-vfio
            │                          ▼
            └──────────────────── vfio-pci
                                       │
                                   to-host
                                       │
                                       ▼
                                  nvidia 宿主
```

`to-vfio` 会把 GPU 从 `D3cold` 唤醒到 `D0`，这是绑定 vfio-pci 和启动 VM 的必要步骤。只想省电就不要执行 `to-vfio`。

## 选项

| 选项 | 作用 |
| --- | --- |
| `--vm NAME` | 切到 vfio 后启动指定 libvirt 虚拟机 |
| `--kill-holders` | 结束仍占用独显的普通进程（先 TERM 再 KILL） |
| `--no-unload` | 切到 vfio 时不尝试卸载 nvidia 模块 |
| `--remove` | `power-off` 时把 GPU 从 PCI 总线移除 |
| `--wake` | `status` 时允许调用 `nvidia-smi`（会唤醒 GPU） |
| `--force` | 允许不干净的 IOMMU group（不推荐） |
| `--dry-run` | 只打印操作，不实际修改 |
| `-q`, `--quiet` | 只写日志，供 libvirt hook 使用 |

环境变量：

| 变量 | 默认 | 作用 |
| --- | --- | --- |
| `GPU_PCI` | 自动检测 | PCI 地址，例如 `0000:01:00.0` |
| `GPU_USER` | `SUDO_USER` 或 `/run/user/*/bus` 的属主 | 停止/启动该用户的 `sunshine` 用户服务 |
| `EXTRA_SERVICES` | `penguin-burnerd` | 额外可能占用 GPU 的系统服务 |
| `LOG_FILE` | `/var/log/gpu-hotswitch.log` | 日志路径 |

## 虚拟机 XML

推荐让脚本负责绑定 vfio-pci，所以用 `managed='no'`：

```xml
<hostdev mode='subsystem' type='pci' managed='no'>
  <source>
    <address domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
  </source>
  <rom bar='on'/>
</hostdev>
```

如果 libvirt 报设备忙或 detach 失败，再检查 `managed='yes'` 与脚本绑定是否冲突。

## 安全与限制

- 只适用于独显不驱动显示的 muxless 机器。
- 切换前会检查 QEMU、IOMMU group、以及 `/proc/<pid>/fd` 中打开的 GPU 设备节点。
- 默认不会强杀进程；`--kill-holders` 也不会杀桌面会话进程。
- 建议 `virsh shutdown` 正常关机，不要直接 `destroy`，否则 FLR 可能失败。
- 少数情况下 GPU 会卡在异常状态，需要重启一次。
- `status` 默认不调用 `nvidia-smi`，因为它会把 GPU 从 `D3cold` 唤醒。
- 宿主机 PRIME 独显渲染与“niri/合成器完全不碰独显”存在取舍；CUDA、NVENC、后台渲染不受影响。
- niri 用户需要在 `~/.config/niri/config.kdl` 加：
  ```kdl
  debug {
      ignore-drm-device "/dev/dri/by-path/pci-0000:01:00.0-render"
  }
  ```
  并按自己的 PCI 地址修改，然后注销重登一次。

## 可选：libvirt 自动切换

```bash
sudo install -m 0755 gpu-hotswitch.sh /usr/local/sbin/gpu-hotswitch
sudo install -m 0755 qemu-hook.example /etc/libvirt/hooks/qemu
sudo sed -i 's/^DOMAIN_NAME=.*/DOMAIN_NAME="win11"/' /etc/libvirt/hooks/qemu
sudo systemctl restart libvirtd
```

hook 在 `prepare` 阶段切到 vfio，在 `release` 阶段切回宿主机。切换失败时会阻止 VM 启动，避免把仍在使用的 GPU 交给 QEMU。

## 排错

```bash
# 当前状态
sudo ./gpu-hotswitch.sh status

# 驱动 / IOMMU
lspci -nnk -s 01:00.0          # 注意：lspci 也可能唤醒 D3cold GPU
cat /sys/bus/pci/devices/0000:01:00.0/driver_override

# 内核日志
sudo dmesg | tail -50

# 脚本 / hook 日志
sudo tail -50 /var/log/gpu-hotswitch.log
sudo journalctl -u libvirtd -n 100 --no-pager
```

`vfio-pci/bind: No such file or directory`：`vfio-pci` 没加载。逐个执行：

```bash
sudo modprobe vfio
sudo modprobe vfio_iommu_type1
sudo modprobe vfio-pci
```

`bind: Device or resource busy`：通常说明设备已经被自动绑定，先检查：

```bash
lspci -nnk -s 01:00.0 | grep 'Kernel driver'
ls -l /dev/vfio/15
```

## 卸载

```bash
sudo rm -f /usr/local/sbin/gpu-hotswitch
sudo rm -f /etc/libvirt/hooks/qemu
sudo systemctl restart libvirtd
```

如果加过 niri 的 `ignore-drm-device`，记得删除并注销重登。

## 许可证

MIT
