# Triển khai trên VastAI

Tài liệu ghi lại cách cụm được dựng trên VastAI ngày 2026-12-21: từng bước đã chạy, vì sao làm như vậy, và những lỗi đã gặp. Cấu hình máy xem [infor-server.md](infor-server.md).

Tóm tắt kết quả:

- Cụm k3s 2 node: `llm-node-1` (server) và `llm-node-2` (agent), mỗi node 1 RTX 5060 Ti 16 GB, nối với nhau qua Tailscale.
- Llama 3.1 8B AWQ-INT4 chạy trên vLLM v0.31, qua Envoy AI Gateway và EPP.
- Smoke test qua gateway: 4/4 PASS. Ép 2 replica: EPP chia request cho cả 2 GPU. KEDA tự giảm về 1 replica khi hết tải.
- Prometheus scrape đủ target (vLLM, Envoy, DCGM trên 2 GPU…), Grafana có 4 dashboard.

## 1. Bức tranh tổng thể

### 1.1 Mạng

```
                Internet
                   │
     Cloudflare Quick Tunnel (API)          SSH (port VastAI map)
                   │                                 │
┌──────────────────┼─────────────────────────────────┼───────────┐
│ Host VastAI (1 IP public, NAT)                     │           │
│                  │                                 │           │
│  ┌───────────────▼──────────┐    Tailscale    ┌────▼─────────┐ │
│  │ VM llm-node-1            │◄───────────────►│ VM llm-node-2│ │
│  │ 10.0.2.15 (NAT QEMU)     │  100.108.99.80  │ 10.0.2.15    │ │
│  │ tailscale0 100.108.99.80 │  100.114.91.111 │ 100.114.91.111│ │
│  └──────────────────────────┘   ~51 Mbps      └──────────────┘ │
└────────────────────────────────────────────────────────────────┘
```

- Mỗi VM nằm sau NAT riêng của QEMU, và cả hai đều có IP `10.0.2.15`. Hai VM không gọi thẳng nhau được.
- Tailscale tạo một mạng chung. k3s dùng IP Tailscale làm `node-ip`, và flannel (VXLAN) chạy trên `tailscale0`, MTU 1230.
- Pod ở hai node gọi nhau qua đường: flannel → tailscale0 → NAT của host → node bên kia. Ping giữa hai pod khoảng 3 ms.

### 1.2 Luồng request

```
Client ──► Cloudflare Tunnel ──► Envoy (llm-gateway-envoy)
                                   │ 1. SecurityPolicy: kiểm API key → gắn x-client-id
                                   │ 2. Rate limit theo token (Redis)
                                   │ 3. AIGatewayRoute: đọc "model" trong body
                                   │ 4. Hỏi EPP (gRPC ext-proc :9002): pod nào?
                                   ▼
                        EPP chọn pod theo hàng chờ, KV cache, prefix cache
                                   │
                    ┌──────────────┴───────────────┐
                    ▼                              ▼
          vLLM trên llm-node-1            vLLM trên llm-node-2
          (đi trong máy)                  (đi qua Tailscale)
```

Envoy gắn key nội bộ (`vllm-api-key`) khi gọi xuống vLLM, nên client không bao giờ thấy key này.

### 1.3 Luồng autoscaling

```
vLLM /metrics ──► Prometheus (15 s) ──► recording rule llm_serving:* ──► KEDA (15 s)
                                                                          │
                       concurrency trung bình > 6/replica  hoặc  KV cache > 0.8
                                                                          ▼
                                                    HPA: 1 ↔ 2 replica
                                                    (lên ngay, xuống sau 600 s)
```

Pod thứ hai luôn rơi vào node còn GPU trống. Mỗi node chỉ có 1 GPU, nên hai pod luôn nằm ở hai node khác nhau.

### 1.4 Luồng model

```
Hugging Face ──curl──► node-1 /opt/models-src ──package-model.sh──► registry (PVC, node-1)
                                                                       │ NodePort 30500
                                         ┌─────────────────────────────┴──────────────┐
                                         ▼ (trong máy, ~50 s)                         ▼ (Tailscale, ~10,5 phút)
                                containerd node-1                            containerd node-2
                                         │                                            │
                                 Image Volume /models (read-only) ◄── pod vLLM + pre-pull DaemonSet
```

Mỗi node chỉ pull image model **một lần** (`pullPolicy: IfNotPresent`, cố định bằng digest). Pre-pull DaemonSet giữ image luôn ở trạng thái đang dùng, nên kubelet không dọn nó.

## 2. Các bước đã chạy

Mọi lệnh chạy bằng `root`. Repo được clone vào `/root/auscaling-vastai` trên cả hai máy. `kubectl` và `helm` chạy trên node-1, với `KUBECONFIG=/etc/rancher/k3s/k3s.yaml`.

### Bước 1: Chuẩn bị hai VM

```bash
# Cả hai máy
hostnamectl set-hostname llm-node-1          # máy 2: llm-node-2
tailscale up --hostname=llm-node-1           # máy 2: llm-node-2
git clone https://github.com/undertanker86/auscaling-vastai.git /root/auscaling-vastai
```

- Hostname phải khác nhau, vì k3s dùng hostname làm tên node. `nodeSelector` trong repo cũng trỏ tới `llm-node-1`. Template VM mặc định đặt tên cả hai máy là `ubuntu`.
- Tailscale đã có sẵn trong image VM của VastAI, chỉ cần đăng nhập.

### Bước 2: Tắt tự động cập nhật

```bash
systemctl disable --now apt-daily-upgrade.timer apt-daily.timer
echo 'DPkg::Lock::Timeout "900";' > /etc/apt/apt.conf.d/99lock-timeout
```

**Lý do:** `unattended-upgrade` đã chạy 54 phút ở 100% CPU, kẹt ở bước tính toán và giữ khóa dpkg, nên `prepare-gpu-node.sh` không cài được gì. Một server đã chốt phiên bản driver, toolkit và k3s thì không nên để hệ thống tự cập nhật. Nếu muốn cập nhật bảo mật, hãy chạy tay vào lúc chủ động.

### Bước 3: `prepare-gpu-node.sh`

```bash
bash infra/node/prepare-gpu-node.sh          # cả hai máy
```

- VM đã có sẵn driver `580.105.08` (CUDA 13.0) và NVIDIA Container Toolkit 1.18.0. Script nâng toolkit lên bản `1.20.1-1` mà repo cố định.
- Script kiểm tra `/var` còn ít nhất 50 GB trống. Lúc đó cả hai máy còn 56 GB.

### Bước 4: k3s

```bash
# node-1 (server)
NODE_IP=100.108.99.80 bash infra/node/install-k3s.sh

# node-2 (agent); token lấy ở node-1: /var/lib/rancher/k3s/server/node-token
K3S_TOKEN=<token> K3S_URL=https://100.108.99.80:6443 NODE_IP=100.114.91.111 bash infra/node/install-k3s.sh
```

- `k3s-config.yaml` và `k3s-agent-config.yaml` có thêm `flannel-iface: tailscale0`.
- Kiểm tra: `kubectl get nodes -o wide` phải thấy 2 node `Ready`, cột `INTERNAL-IP` là IP `100.x`.
- Đã kiểm tra mạng pod: một pod busybox ở node-1 ping pod ở node-2 được (3 ms), DNS cluster chạy bình thường.

### Bước 5: Containerd bỏ layer nén

```bash
# cả hai máy
install -D -m 0644 infra/node/containerd-discard-unpacked-layers.toml \
  /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/discard-unpacked-layers.toml
systemctl restart k3s        # node-2: systemctl restart k3s-agent
```

Kết quả: thư mục content của containerd chỉ còn khoảng 60 MB, mỗi image chỉ giữ bản đã giải nén.

### Bước 6: GPU Operator

```bash
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia
helm upgrade --install gpu-operator nvidia/gpu-operator --version v26.7.2 \
  -n gpu-operator --create-namespace -f platform/gpu-operator/values.yaml --wait
```

Kiểm tra: mỗi node phải có `nvidia.com/gpu: 1` và nhãn `nvidia.com/gpu.product=NVIDIA-GeForce-RTX-5060-Ti`.

### Bước 7: Phần nền

Đây là thứ tự **đúng** (xem lưu ý 4.2 về Envoy Gateway và AI Gateway):

```bash
# cert-manager → KServe
helm upgrade --install cert-manager jetstack/cert-manager --version v1.21.2 \
  -n cert-manager --create-namespace --set crds.enabled=true --wait
helm upgrade --install kserve-crd oci://ghcr.io/kserve/charts/kserve-crd --version v0.21.0 -n kserve --create-namespace --wait
helm upgrade --install kserve oci://ghcr.io/kserve/charts/kserve-resources --version v0.21.0 \
  -n kserve -f platform/kserve/values.yaml --wait

# CRD InferencePool / InferenceObjective
kubectl apply --server-side -f platform/inference-extension/crds-v1.0.2.yaml

# Redis (đếm rate limit) → Envoy Gateway (kèm CRD Gateway API) → Envoy AI Gateway
kubectl apply -k platform/redis
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm --version v1.8.1 \
  -n envoy-gateway-system --create-namespace -f platform/envoy-gateway/values.yaml --wait
helm upgrade --install aieg-crd oci://docker.io/envoyproxy/ai-gateway-crds-helm --version v1.1.0 \
  -n envoy-ai-gateway-system --create-namespace
helm upgrade --install aieg oci://docker.io/envoyproxy/ai-gateway-helm --version v1.1.0 \
  -n envoy-ai-gateway-system --wait

# Registry trong cụm (Secret tạo theo platform/registry/registry-auth-secret.yaml.example)
kubectl apply -k platform/registry

# KEDA
helm upgrade --install keda kedacore/keda --version 2.21.0 -n keda --create-namespace -f platform/keda/values.yaml --wait

# Observability (Secret monitoring/grafana-admin tạo trước)
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack --version 89.2.0 \
  -n monitoring -f platform/kube-prometheus-stack/values.yaml --wait
helm upgrade --install loki grafana-community/loki --version 20.0.1 -n monitoring -f platform/loki/values.yaml --wait
helm upgrade --install alloy grafana/alloy --version 1.14.3 -n monitoring -f platform/alloy/values.yaml --wait
kubectl apply -f observability/podmonitors/ -f observability/servicemonitors/
kubectl apply -k observability/rules/recording
kubectl apply -k observability/rules/alerts
kubectl apply -k observability/dashboards
```

### Bước 8: containerd đăng nhập registry

Trên cả hai máy, tạo `/etc/rancher/k3s/registries.yaml` từ `infra/node/registries.yaml.example`, với quyền `600`. Điền username và mật khẩu lấy từ Secret `registry/registry-auth`, rồi restart `k3s` hoặc `k3s-agent`. Mật khẩu được chuyển thẳng từ node-1 sang node-2 qua SSH, không ghi ra màn hình.

### Bước 9: Model

```bash
# node-1: tải đúng revision, ghi checksum
REV=db1f81ad4b8c7e39777509fac66c652eb0a52f91
# tải từng file của hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4@$REV vào /opt/models-src/llama31-8b-awq
sha256sum * > SHA256SUMS

bash serving/models/package-model.sh /opt/models-src/llama31-8b-awq models/llama31-8b \
  "https://huggingface.co/hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4/tree/$REV"
# → 100.108.99.80:30500/models/llama31-8b@sha256:c7d32c7a93559e30bd6daebcc2977b54aa4996ca206f1c327f6be75caf8e8210
```

- Model không bị gated nên không cần HF token. Dung lượng 5,4 GB.
- Đóng gói và push mất khoảng 9 phút. Digest mới đã được ghi vào `serving/kserve/models/llama31-8b/inferenceservice.yaml`.
- Sau khi push, đã xóa `/opt/models-src` để lấy lại 5,4 GB vì ổ node-1 sắp đầy (xem 4.6). Muốn đóng gói lại thì tải lại đúng `REV` ở trên.

### Bước 10: Secret và key

| Secret | Namespace | Nội dung |
|---|---|---|
| `vllm-api-key` | llm-serving | `key` (vLLM đọc) và `apiKey` (BackendSecurityPolicy đọc), cùng một giá trị |
| `gateway-api-keys` | llm-serving | key của client: `admin`, `open-webui`, `loadtest` (tạo bằng `serving/gateway/api-key.sh add <tên>`) |
| `open-webui` | open-webui | `WEBUI_SECRET_KEY`, `OPENAI_API_KEY` (= key `open-webui` ở trên) |
| `registry-auth` | registry | htpasswd + username/password |
| `grafana-admin` | monitoring | `admin-user=admin`, `admin-password` ngẫu nhiên |

Key của client được lưu trên node-1 tại `/root/llm-keys/<tên>.key`, quyền 600. Đọc lại:

```bash
cat /root/llm-keys/admin.key
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

### Bước 11: Serving, gateway, autoscaling

```bash
kubectl apply -k serving/models               # namespace llm-serving
kubectl apply -k serving/kserve               # ClusterServingRuntime, InferenceService, pre-pull DaemonSet
kubectl apply -k serving/inference-pool       # InferencePool + EPP
kubectl apply -k serving/gateway              # Gateway, route, API key, rate limit
kubectl apply -k autoscaling/pdb
kubectl apply -k autoscaling/scaledobjects
kubectl apply -k serving/open-webui           # CHƯA apply serving/open-webui/tunnel.yaml (xem 4.9)
kubectl apply -k platform/cloudflared         # tunnel cho API
```

Trên node-2, đã chạy trước `k3s crictl pull vllm/vllm-openai:v0.31.0` (mất khoảng 3,5 phút), để lần scale lên đầu tiên không phải chờ tải image 9 GB.

### Bước 12: Kiểm tra

| Kiểm tra | Kết quả |
|---|---|
| `serving/tests/smoke.sh` qua gateway | models, stream (34 chunk + `[DONE]`), wrong-model 404, no-key 401: **4/4 PASS** |
| Tạm đặt `minReplicaCount: 2` | Pod thứ 2 lên ở node-2 sau ~318 s (lần đầu) |
| 16 request song song qua gateway | 16 × HTTP 200. Số request thành công đếm từ metric của vLLM: node-1 5, node-2 12 |
| Trả ScaledObject về file trong repo | `min=1 max=2`, KEDA `Ready=True`, tự giảm về 1 replica |
| Prometheus targets | tất cả `up`: vLLM, Envoy, AI Gateway, ratelimit, DCGM ×2, kubelet… |
| Recording rule | `llm_serving:vllm_concurrency:sum` có dữ liệu |

## 3. Sử dụng

### Gọi API

URL của quick tunnel **đổi mỗi khi pod `cloudflared` restart**. Lấy URL hiện tại bằng:

```bash
kubectl -n cloudflared logs deploy/cloudflared | grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' | tail -1
```

```bash
curl https://<url>/v1/chat/completions \
  -H "Authorization: Bearer $(cat /root/llm-keys/admin.key)" -H "Content-Type: application/json" \
  -d '{"model":"llama31-8b","messages":[{"role":"user","content":"Xin chào"}]}'
```

### Grafana, Prometheus, Open WebUI từ máy cá nhân

Lệnh SSH lấy ở nút chìa khóa của instance node-1 trên VastAI. Thêm `-L` để mở tunnel:

```bash
ssh -p <ssh_port_1> root@<ip_public> -L 3000:localhost:3000 -L 8081:localhost:8081
# trên node-1:
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
kubectl -n open-webui port-forward svc/open-webui 8081:8080
```

Sau đó mở `http://localhost:3000` (Grafana) và `http://localhost:8081` (Open WebUI) trên trình duyệt.

## 4. Lưu ý và lỗi đã gặp

### 4.1 `unattended-upgrade` treo, khóa apt

Mô tả và cách xử lý ở bước 2. Nếu thuê VM mới, nên tắt timer **ngay sau khi SSH vào**.

### 4.2 AI Gateway phải cài **sau** Envoy Gateway

Nếu cài `ai-gateway-helm` trước, controller sẽ rơi vào CrashLoopBackOff với lỗi:

```
no matches for kind "Gateway" in version "gateway.networking.k8s.io/v1"
```

CRD Gateway API đi kèm chart Envoy Gateway. Nếu lỡ cài sai thứ tự, cài Envoy Gateway xong thì chạy `kubectl -n envoy-ai-gateway-system rollout restart deploy/ai-gateway-controller`, rồi chạy lại `helm upgrade` cho `aieg`, vì release đó đang ở trạng thái `failed`.

### 4.3 Chart Loki 20.0.1 đã chuyển repo

Repo `grafana` chỉ còn chart loki 7.x. Bản 20.0.1 nằm ở `https://grafana-community.github.io/helm-charts`. Header của `platform/loki/values.yaml` đã được cập nhật.

### 4.4 `vllm-api-key` cần đủ hai khóa

InferenceService đọc khóa `key`, còn BackendSecurityPolicy của AI Gateway đọc khóa `apiKey`. File `serving/api-key-secret.yaml.example` chỉ ghi `key`. Phải tạo Secret có **cả hai** khóa với cùng giá trị, nếu không gateway sẽ gọi vLLM mà thiếu key và nhận về 401.

### 4.5 Băng thông giữa hai node thấp

Qua Tailscale chỉ đạt khoảng **51 Mbps**, vì traffic phải đi ra NAT của host rồi quay lại. Node-2 pull image model (4,9 GB) mất **10 phút 35 giây**, trong khi node-1 chỉ mất 50 giây. Việc này chỉ xảy ra khi đổi digest model hoặc thuê lại máy mới. Request và metric rất nhỏ nên không bị ảnh hưởng.

### 4.6 Ổ đĩa sát ngưỡng

| | node-1 | node-2 |
|---|---|---|
| Đã dùng / tổng | 54 / 73 GB (74%) | 55 / 73 GB (75%) |
| containerd (image đã giải nén) | 31 GB | 36 GB |

- Riêng image vLLM v0.31 đã chiếm khoảng 20 GB trở lên sau khi giải nén.
- Kubelet bắt đầu dọn image không dùng khi ổ vượt **85%**, và evict pod khi chỗ trống image fs dưới khoảng **15%**.
- Prometheus (giữ 7 ngày, PVC 20 Gi) và Loki (7 ngày) sẽ lớn dần. Theo dõi bằng `df -h /`. Nếu sắp đầy, giảm `retention` trong `platform/kube-prometheus-stack/values.yaml`, hoặc dọn bằng `k3s crictl rmi --prune`.
- Ổ VastAI không tăng được sau khi thuê. Lần sau nên thuê ít nhất 100 GB mỗi node.

### 4.7 Cold start lâu hơn ở nhà

| | Cụm ở nhà (RTX 3060) | VastAI (RTX 5060 Ti) |
|---|---|---|
| Load weights | vài giây | ~9 s (5,39 GiB) |
| torch.compile | 12–13 s (không cache) | 25,6 s (không cache) |
| Capture CUDA graph | ~27 s | **~100–110 s, 2 lần** |
| Khởi tạo engine tổng | — | **250 s** |
| Pod thứ 2 Ready (lần đầu) | 59–81 s | ~318 s |

- Phần chậm nhất là capture CUDA graph. Cache compile (`/opt/vllm-cache`) không giúp được bước này.
- Hệ quả: khi tải tăng, phải mất khoảng 4–5 phút replica thứ hai mới nhận việc. Trong khoảng đó TTFT sẽ vượt SLO.
- Hướng xử lý, cần đo lại trước khi chọn: giảm số kích thước CUDA graph cần capture trong tham số vLLM, hoặc giữ `minReplicaCount: 2` khi demo.

### 4.8 Sức chứa khác cụm ở nhà, phải đo lại ngưỡng KEDA

- vLLM báo **KV cache 43.872 token**. Với `max-model-len` 16.384, nó chứa được tối đa **2,68 request dài cùng lúc**.
- Ngưỡng `threshold: "6"` trong ScaledObject được tính từ số đo trên RTX 3060. Chạy `loadtest/scenarios/bench.sh capacity` trên cụm này rồi tính lại theo [autoscaling/README.md](autoscaling/README.md).
- GPU Blackwell chạy được model AWQ-INT4 với vLLM v0.31: smoke test đã PASS.

### 4.9 Open WebUI chưa public

`serving/open-webui/tunnel.yaml` **chưa được apply**, vì người đăng ký đầu tiên trên Open WebUI sẽ thành admin. Làm theo thứ tự:

1. Mở Open WebUI qua port-forward (mục 3) và đăng ký tài khoản admin.
2. Rồi mới chạy `kubectl apply -f serving/open-webui/tunnel.yaml`.
3. Lấy URL: `kubectl -n open-webui logs deploy/cloudflared | grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' | tail -1`.

### 4.10 Quick tunnel

- URL đổi mỗi khi pod restart, và quick tunnel không cam kết uptime.
- Quick tunnel không hỗ trợ SSE, nên stream qua URL `trycloudflare.com` có thể bị gom lại thành một cục. Muốn stream ổn định thì dùng named tunnel (cần tài khoản Cloudflare và domain), hoặc port-forward.

### 4.11 Desktop KDE chiếm một ít VRAM

Template **Ubuntu Desktop (VM)** chạy Xorg, kwin và plasmashell, chiếm khoảng 143 MiB VRAM trên mỗi GPU. vLLM vẫn đủ chỗ (`gpu-memory-utilization=0.80`). Muốn giải phóng thì chạy `systemctl isolate multi-user.target`. Lần sau nên chọn template **Ubuntu 22.04 VM** (không có desktop).

### 4.12 Khi stop hoặc destroy instance

- **Stop:** ổ đĩa giữ nguyên (image, PVC, cache). Khi start lại, IP Tailscale vẫn giữ, nhưng port SSH của VastAI có thể đổi.
- **Destroy:** mất toàn bộ cụm. Trước khi destroy, sao lưu `/root/llm-keys`, các Secret và kết quả loadtest, rồi xóa hai máy khỏi Tailscale admin.

## 5. Phân tích kết quả đã thử

Số liệu lấy từ metric vLLM (Prometheus), access log của Envoy (Loki), kube-state-metrics và các lệnh đo trực tiếp. Tất cả đo ngày 2026-12-21.

### 5.1 Mạng

| Phép đo | Kết quả | Nhận xét |
|---|---|---|
| `tailscale ping` node-1 → node-2 | direct, ~3 ms | Không đi qua relay DERP |
| `ping` qua Tailscale | trung bình 10,8 ms, có lúc 44 ms, 0% mất gói | Có jitter nhưng không mất gói |
| Pod ↔ pod (flannel trên Tailscale) | ~3,3 ms | Overlay chồng overlay nhưng độ trễ vẫn thấp |
| Băng thông TCP 1 GB | **51 Mbps** | Là điểm nghẽn duy nhất của mạng |
| Pull image model 4,9 GB | node-1: 50 s / node-2: **10 phút 35 s** (~62 Mbps) | Khớp với 51 Mbps đo trực tiếp |
| Pull image vLLM 9 GB từ Docker Hub (node-2) | 3 phút 28 s (~350 Mbps) | Internet nhanh gấp ~7 lần đường giữa 2 node |

Kết luận: giữa hai node, **độ trễ thì tốt nhưng băng thông thấp**. Với serving thì không sao, vì mỗi request chỉ vài KB. Băng thông chỉ ảnh hưởng tới việc chuyển dữ liệu lớn, cụ thể là image model. Nếu sau này đổi model thường xuyên, nên để mỗi node tự pull từ một registry trên internet thay vì pull từ registry trong cụm.

### 5.2 Smoke test (1 replica)

| Kiểm tra | Kết quả | Độ trễ tại gateway |
|---|---|---|
| `/v1/models` | PASS | — |
| Stream, 32 token | PASS, 34 chunk + `[DONE]` | 538 ms (45 token vào, 32 token ra) |
| Model sai tên | PASS, 404 | 2 ms: gateway từ chối luôn, không gọi xuống vLLM |
| Thiếu API key | PASS, 401 | Gateway từ chối ở SecurityPolicy |

Cả bốn lớp của gateway đều hoạt động đúng: xác thực, định tuyến theo model, EPP và backend security policy (gắn `vllm-api-key`).

### 5.3 Đợt 16 request song song (2 replica)

16 request được gửi cùng lúc qua gateway. Mỗi request có 51 token đầu vào và `max_tokens` 64.

**Độ trễ tại gateway** (access log Envoy):

| | Giá trị |
|---|---|
| Request thành công | 16/16 (HTTP 200) |
| Thời gian từ đầu đến cuối | min 662 ms / p50 969 ms / max 1.007 ms |
| Token sinh ra | 29–64 token mỗi request. Request nào chạm 64 token thì mất ~1 s, request ngắn mất ~0,7 s |

**Bên trong vLLM** (giá trị trung bình mỗi request, tính từ `_sum/_count`):

| | node-1 (pod `4l24g`) | node-2 (pod `jt4r8`) |
|---|---|---|
| Số request (gồm 1 của smoke test) | 5 | 12 |
| TTFT | 127 ms | 147 ms |
| Prefill | 40 ms | 96 ms |
| TPOT (thời gian mỗi token) | 12 ms | 13 ms |
| Decode | 687 ms | 644 ms |
| Thời gian chờ trong hàng đợi | 0 | 0 |
| End-to-end | 813 ms | 791 ms |
| Tỉ lệ trúng prefix cache | 45% | 57,5% |

Nhận xét:

- **Overhead của gateway rất nhỏ.** Trung bình mỗi request mất ~859 ms đo tại gateway và ~798 ms đo trong vLLM. Phần chênh ~60 ms gồm xác thực key, rate limit qua Redis, gọi EPP, và đường Tailscale với các request sang node-2.
- **Đi qua Tailscale không làm chậm đáng kể.** Request ở node-2 có TTFT chỉ cao hơn node-1 khoảng 20 ms. Phần prefill cao hơn ở node-2 là do node-2 xử lý 12 request cùng lúc, còn node-1 chỉ có 4.
- **GPU còn rất dư tải.** Node-2 chạy 12 request đồng thời mà TPOT vẫn chỉ 13 ms và hàng đợi bằng 0. Để so sánh, ở nhà RTX 3060 có TPOT p50 19 ms khi tải chỉ 0,5 req/s. Hai phép đo không cùng điều kiện, nhưng có thể thấy RTX 5060 Ti decode nhanh hơn rõ rệt.
- **EPP chia lệch 4 : 12 là đúng thiết kế, không phải lỗi.** Cả 16 prompt dùng chung chat template và cùng mở đầu bằng "Viết một câu về số…". Scorer prefix cache của EPP ưu tiên gửi sang pod đã có sẵn prefix đó (node-2 trúng cache 57,5%). Đây chính là hành vi giúp kịch bản `shared-prefix-high` trong [serving/inference-pool/README.md](serving/inference-pool/README.md) đạt goodput 100%. Nếu prompt khác nhau hoàn toàn, request sẽ được chia đều hơn.

### 5.4 Autoscaling

Mốc thời gian lấy từ kube-state-metrics, giờ UTC:

| Thời điểm | Sự kiện |
|---|---|
| 09:41:54 | HPA desired = 1, pod đầu tiên bắt đầu (pull image vLLM lần đầu) |
| 09:51:39 | Replica 1 Ready, sau ~10 phút: pull image + 250 s khởi tạo engine |
| 09:55:39 | Tạm đặt `minReplicaCount: 2`, desired = 2 |
| ~10:00:50 | Replica 2 Ready trên node-2, sau **~5 phút 15 s** |
| 10:08:09 | Sau khi trả lại `min=1`: desired = 1, replica 2 bị tắt |

Nhận xét:

- **Việc scale lên là ép bằng tay, chưa phải do tải.** Đợt 16 request chỉ kéo dài khoảng 1 giây, nằm gọn giữa hai lần Prometheus scrape (15 s), nên `num_requests_running` và `kv_cache_usage_perc` ghi nhận được vẫn là 0. Trigger concurrency (> 6) và KV cache (> 0,8) **chưa được thử bằng tải thật**.
- **Chuỗi KEDA → HPA → Deployment chạy đúng**: ScaledObject `Ready=True`, HPA đọc được cả hai metric (`0/6 (avg)`, `0/800m`), và việc giảm replica diễn ra theo chính sách.
- **Thời gian scale lên ~5 phút là điểm yếu lớn nhất** (ở nhà là 59–81 s). Trong đó ~250 s là khởi tạo engine vLLM, mà phần lớn là hai lần capture CUDA graph, mỗi lần 100–110 s. Theo kịch bản S2 ở nhà, KEDA quyết định scale sau khoảng 46 s. Nên trên cụm này, khi tải tăng đột ngột sẽ có **~6 phút** chỉ 1 replica gánh toàn bộ tải.

### 5.5 Sức chứa

| | RTX 3060 (ở nhà) | RTX 5060 Ti (VastAI) |
|---|---|---|
| VRAM vLLM dùng (`0.80`) | ~9,6 GB | ~12,7 GB |
| Weights | ~5,4 GB | 5,39 GiB |
| KV cache | — | **5,36 GiB = 43.872 token** |
| Số request 16k token chạy cùng lúc | — | 2,68 |
| Mức chịu tải đạt SLO (1 replica) | 1,0 req/s, C max ≈ 8,5 | **chưa đo** |

KV cache 43.872 token tương đương khoảng 57 request cỡ 768 token (512 vào + 256 ra, như bài đo ở nhà). Vì vậy ở tải thông thường, giới hạn sẽ nằm ở tốc độ tính toán chứ không phải bộ nhớ. Chỉ với prompt rất dài thì trigger KV cache > 0,8 mới bật trước trigger concurrency.

### 5.6 Thời gian các thao tác

| Thao tác | Ở nhà | VastAI | Nguyên nhân |
|---|---|---|---|
| `package-model.sh` | 309 s | ~540 s | Ổ và CPU của VM chậm hơn khi build và push 5,4 GB |
| Pull model trên node không có registry | 74 s (LAN) | 635 s | Tailscale chỉ ~51 Mbps |
| Pod vLLM Ready (đã có image) | 59–81 s | ~250–318 s | Capture CUDA graph chậm |

### 5.7 Chưa kiểm chứng được

1. **Sức chứa 1 replica và ngưỡng KEDA:** chưa chạy `loadtest/scenarios/bench.sh capacity`. Ngưỡng `6` đang dùng là của RTX 3060.
2. **Autoscaling theo tải thật:** chưa chạy kịch bản S1–S6 (`loadtest/scenarios/run-scenario.sh`).
3. **EPP so với ClusterIP:** chưa chạy inference-perf.
4. **Cold start khi đã có cache:** chưa đo lại lần thứ hai. Cache torch.compile sẽ giảm được ~25 s, nhưng capture CUDA graph thì không được cache.
5. **Stream qua Cloudflare quick tunnel:** chưa thử với client bên ngoài.

Thứ tự nên làm: (1) đo sức chứa, rồi tính lại ngưỡng; (2) thử giảm thời gian capture CUDA graph; (3) chạy S2 và S4 để kiểm tra autoscaling khi cold start dài.

## 6. Kiểm tra nhanh trạng thái cụm

```bash
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
kubectl get nodes -o wide
kubectl -n llm-serving get pods -o wide
kubectl -n llm-serving get scaledobject,hpa
kubectl -n envoy-gateway-system port-forward svc/llm-gateway-envoy 18080:80 &
bash serving/tests/smoke.sh http://localhost:18080 "$(cat /root/llm-keys/admin.key)"
df -h /
```
