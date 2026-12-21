# Thông tin server VastAI

Cụm chạy trên **2 VM VastAI, mỗi VM 1 GPU RTX 5060 Ti 16 GB**, nối với nhau bằng Tailscale. Cấu trúc giống cụm 2 node ở nhà: một máy làm k3s server, một máy làm agent.

Kiểm tra ngày 2026-12-21.

## 1. Hai máy

| | llm-node-1 (server) | llm-node-2 (agent) |
|---|---|---|
| SSH | `ssh -p <ssh_port_1> root@<ip_public>` | `ssh -p <ssh_port_2> root@<ip_public>` |
| IP Tailscale | `100.108.99.80` | `100.114.91.111` |
| Vai trò | control-plane + GPU worker, chạy registry, Prometheus, Grafana, Loki | GPU worker |
| GPU | RTX 5060 Ti 16 GB | RTX 5060 Ti 16 GB |
| Driver / CUDA tối đa | 580.105.08 / 13.0 | 580.105.08 / 13.0 |
| vCPU / RAM | 23 / 98 GB | 11 / 49 GB |
| Ổ đĩa | 73 GB, còn trống 57 GB | 73 GB, còn trống 57 GB |
| Template | Ubuntu Desktop (VM), `vastai/kvm:ubuntu_desktop_22.04` | như máy 1 |
| OS | Ubuntu 22.04.5 | Ubuntu 22.04.5 |
| Host VastAI | cùng một host | cùng một host |

Máy có nhiều CPU và RAM hơn làm server, vì nó chạy thêm phần nền và observability.

## 2. Mạng giữa hai máy

### Vì sao phải dùng Tailscale

- Hai VM dùng **mạng NAT mặc định của QEMU**: cả hai đều có IP `10.0.2.15`, gateway `10.0.2.2`, và cùng MAC `52:54:00:12:34:56`. Mỗi VM nằm trong một mạng riêng, nên **không gọi thẳng nhau bằng IP nội bộ được**.
- Overlay network của VastAI không dùng được: chỉ hỗ trợ template Docker (không hỗ trợ VM) và chỉ có trên cluster A100/H100/H200.
- Đi qua IP public của host (hai máy dùng chung một IP) thì chỉ tới được các port TCP VastAI đã map, và mỗi port bị đổi sang số ngẫu nhiên. Flannel cần UDP 8472 cùng một port trên mọi node, nên không chạy được.

Tailscale đã cài sẵn trong image VM. Mỗi máy chỉ cần chạy `tailscale up --hostname=llm-node-N`.

### Kết quả đo

| | Kết quả |
|---|---|
| Đường đi | Direct (qua IP public của host), không đi qua relay DERP |
| Độ trễ | Trung bình ~10 ms (2–44 ms), không mất gói |
| Băng thông node-1 → node-2 | **~51 Mbps** (1 GB mất 166 s) |
| Tải xuống từ internet | ~1,4 Gbps theo thông tin VastAI |

Băng thông thấp vì traffic phải đi ra NAT của host rồi quay ngược vào, nhiều khả năng bị giới hạn bởi upload của host (~80 Mbps).

### Ảnh hưởng

- Request, token stream và metric chỉ vài KB nên không sao. TTFT cộng thêm khoảng 10 ms khi request được gửi sang node-2.
- **node-2 pull image model (~5 GB) từ registry trên node-1 mất khoảng 13–14 phút.** Việc này chỉ xảy ra **một lần**: image được lưu trên node (`pullPolicy: IfNotPresent` + digest), và pre-pull DaemonSet giữ image không bị kubelet dọn. Chỉ phải pull lại khi đổi digest model hoặc thuê lại máy mới.
- Image vLLM và các image nền pull thẳng từ internet, không đi qua Tailscale.

## 3. Cấu hình k3s cho cụm này

- `node-ip` = IP Tailscale của từng máy (truyền qua `NODE_IP`).
- `flannel-iface: tailscale0` trong `infra/node/k3s-config.yaml` và `infra/node/k3s-agent-config.yaml`, để flannel gửi traffic giữa pod qua Tailscale.
- Hostname hệ điều hành phải khác nhau, vì k3s dùng hostname làm tên node: `llm-node-1`, `llm-node-2`. Mặc định cả hai VM đều tên `ubuntu`.
- Registry: NodePort `30500` trên node-1, các node pull qua `100.108.99.80:30500`.

## 4. Những chỗ đã sửa trong repo

| File | Cũ | Mới |
|---|---|---|
| `infra/node/k3s-config.yaml`, `k3s-agent-config.yaml` | — | thêm `flannel-iface: tailscale0` |
| `platform/registry/registry.yaml` | `nodeSelector` `s12gbn3-system-product-name` | `llm-node-1` |
| `loadtest/inference-perf/job.yaml`, `run.sh` | `nodeSelector` `s12gbn3-system-product-name` | `llm-node-1` |
| `infra/node/registries.yaml.example` | `192.168.1.147:30500` | `100.108.99.80:30500` |
| `serving/models/package-model.sh` | `PULL_HOST` mặc định `192.168.1.147:30500` | `100.108.99.80:30500` |
| `serving/kserve/models/llama31-8b/inferenceservice.yaml` | `192.168.1.147:30500/...@sha256:fac62d...` | `100.108.99.80:30500/...@sha256:c7d32c...` |
| `platform/loki/values.yaml` | ghi chú chart `grafana/loki` | chart nằm ở repo `grafana-community` |

Digest `c7d32c...` là image model đã đóng gói trên cụm VastAI (2026-12-21). Nếu đóng gói lại, phải thay bằng digest mới mà `package-model.sh` in ra: build lại có thể ra digest khác dù nội dung model giống hệt.

Chi tiết quá trình cài và các lưu ý: [implementation_for_vastai.md](implementation_for_vastai.md).

## 5. Thứ tự triển khai

1. Trên cả hai máy: đổi hostname, đăng nhập Tailscale, chạy `nvidia-smi` và `df -h /var`.
   ```bash
   sudo hostnamectl set-hostname llm-node-1   # máy 2: llm-node-2
   sudo tailscale up --hostname=llm-node-1    # máy 2: llm-node-2
   ```
2. Trên cả hai máy: `sudo bash infra/node/prepare-gpu-node.sh`
3. node-1 (server):
   ```bash
   sudo NODE_IP=100.108.99.80 bash infra/node/install-k3s.sh
   sudo cat /var/lib/rancher/k3s/server/node-token
   ```
4. node-2 (agent):
   ```bash
   sudo K3S_URL=https://100.108.99.80:6443 NODE_IP=100.114.91.111 bash infra/node/install-k3s.sh
   ```
5. Trên node-1: `kubectl get nodes -o wide`. Phải thấy 2 node `Ready`, cột `INTERNAL-IP` là IP `100.x`.
6. Trên cả hai máy: copy `infra/node/containerd-discard-unpacked-layers.toml` vào `/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/`, rồi restart `k3s` hoặc `k3s-agent`.
7. Cài GPU Operator, chạy `infra/node/gpu-test-pod.yaml`. Mỗi node phải báo `nvidia.com/gpu: 1`.
8. Cài phần nền theo `platform/`: registry, Redis, Envoy Gateway, KServe, KEDA, kube-prometheus-stack, Loki, Alloy.
9. Copy `infra/node/registries.yaml.example` thành `/etc/rancher/k3s/registries.yaml` trên cả hai máy, điền mật khẩu, quyền 600, rồi restart k3s.
10. Trên node-1: tải model, chạy `package-model.sh`, cập nhật digest trong InferenceService.
11. Apply `serving/`, `autoscaling/`, `observability/`. Chờ pre-pull trên node-2 (khoảng 13–14 phút lần đầu), rồi chạy `serving/tests/smoke.sh`.
12. Đo lại bằng `loadtest/scenarios/bench.sh capacity`, xem mục 6.

## 6. Khác biệt so với cụm ở nhà cần kiểm tra

- **GPU Blackwell (RTX 5060 Ti) thay cho RTX 3060.** Cần xác nhận vLLM v0.31 chạy được model AWQ-INT4 trên GPU này. Chạy `smoke.sh` trước khi làm gì khác.
- **16 GB VRAM thay cho 12 GB.** `gpu-memory-utilization=0.80` tương đương ~12,7 GB, nên KV cache lớn hơn và sức chứa mỗi replica sẽ khác. Phải đo lại rồi chỉnh `threshold: "6"` trong `autoscaling/scaledobjects/llama31-8b.yaml`.
- **Desktop KDE chiếm ~143 MiB VRAM** (Xorg, kwin, plasmashell). vLLM vẫn đủ chỗ. Nếu muốn giải phóng: `sudo systemctl isolate multi-user.target`.
- **Ổ đĩa 73 GB.** Thuê xong không tăng được. Nếu node-1 thiếu chỗ, giảm `retention` của Prometheus (đang là `7d`).

## 7. Truy cập

- **SSH**: lệnh SSH lấy ở nút chìa khóa của từng instance trên VastAI (IP và port không ghi vào repo public). `kubectl` và `helm` chạy trên node-1.
- **Web UI và API**: qua Cloudflare Tunnel (`platform/cloudflared`, `serving/open-webui/tunnel.yaml`). Không mở port nào trên VastAI.
- **Grafana**: port-forward qua SSH:
  ```bash
  ssh -p <ssh_port_1> root@<ip_public> -L 3000:localhost:3000
  # trên node-1: kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
  ```
- Không mở NodePort `30500` (registry) hay `6443` ra internet. Các node chỉ gọi nhau qua Tailscale.

## 8. Lưu ý khi dùng VastAI

- **Stop instance vẫn tính tiền ổ đĩa.** Khi stop, GPU có thể bị người khác thuê và instance không start lại ngay được. Dữ liệu trên ổ vẫn còn, gồm image đã pull, PVC và cache vLLM.
- **Destroy là mất hết**: model trong registry, metric, log, lịch sử chat, cụm k3s. Trước khi destroy, sao lưu digest model, Secret (API key, registry auth), dashboard đã chỉnh và kết quả loadtest.
- **Max Duration**: mỗi máy có thời hạn cho thuê tối đa (hiện ~1 tháng 11 ngày). Hết hạn là instance bị dừng.
- **Tailscale**: hai máy dùng tài khoản Tailscale của bạn. Khi destroy instance, xóa luôn hai máy khỏi Tailscale admin.
- **Bí mật**: các file `*.example` sau khi điền mật khẩu hoặc API key thật thì không commit lên Git.
- **Số liệu**: khi báo cáo số liệu mới, ghi rõ môi trường (VastAI, RTX 5060 Ti, Tailscale) để không nhầm với số đo của cụm ở nhà trong README.
