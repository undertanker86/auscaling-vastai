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

- **QUIC không ra được khỏi NAT của VM VastAI.** Với cấu hình gốc, cloudflared dùng QUIC (UDP 7844), mọi lần kết nối đều `timeout: no recent network activity`, và pod không bao giờ Ready (readiness 503 suốt 2 giờ). URL `trycloudflare.com` vẫn được cấp và in ra log, nên **trông như đã chạy, nhưng thực ra chưa thông**. Đã sửa bằng `--protocol=http2` (TCP 443) trong `platform/cloudflared/cloudflared.yaml` và `serving/open-webui/tunnel.yaml`. Kiểm tra lại từ internet: không key thì 401, có key thì 200. Bài học: phải xem pod **Ready**, không chỉ xem log có URL.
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
| Mức chịu tải đạt SLO (1 replica) | 1,0 req/s, C max ≈ 8,5 | **2,5 req/s** (bão hòa ~2,45 req/s) |

**Kết quả `bench.sh capacity`** chạy trong pod vLLM trên node-1, 2026-12-21 10:30–11:46 UTC. Gồm input 512 / output 256 token (±30%), tải Poisson, SLO TTFT ≤ 2 s và TPOT ≤ 100 ms. Kết quả lưu ở `loadtest/results/2026-12-21-capacity/` trên node-1. Cột "đang chạy" và "KV" lấy từ `kv_sampler.py`, ghi trong lúc đo.

| Rate (req/s) | Goodput | TTFT p50 / p95 (ms) | TPOT p50 / p95 (ms) | E2E TB (s) | Đang chạy TB / max | Chờ TB | KV TB / max |
|---|---|---|---|---|---|---|---|
| 0.5 | 100% | 229 / 337 | 14 / 16 | 3,8 | 1,7 / 6 | 0 | 2% / 10% |
| 1.0 | 100% | 233 / 341 | 16 / 20 | 4,4 | 3,7 / 10 | 0 | 5% / 16% |
| 1.5 | 100% | 246 / 450 | 19 / 30 | 5,6 | 7,3 / 23 | 0 | 11% / 34% |
| 2.0 | 100% | 274 / 625 | 25 / 39 | 7,0 | 12,0 / 33 | 0 | 18% / 50% |
| 2.5 | 100% | 328 / 736 | 41 / 73 | 11,8 | 25,2 / 63 | 0 | 37% / 92% |
| 3.0 | 12% | 14.203 / 33.787 | 104 / 111 | 40,2 | 56,8 / 72 | 31,9 | 84% / 100% |
| 4.0 | 5% | 50.444 / 99.398 | 105 / 115 | 75,6 | 59,5 / 74 | 110,6 | 87% / 100% |
| 5.0 | 4% | 87.691 / 172.117 | 106 / 112 | 113,0 | 60,9 / 76 | 198,9 | 90% / 100% |
| 6.0 | 2% | 122.655 / 240.027 | 105 / 115 | 151,3 | 62,3 / 80 | 289,7 | 91% / 100% |

- **Sức chứa gấp ~2,5 lần RTX 3060** (2,5 so với 1,0 req/s). Throughput tối đa khoảng 630 token/s.
- Khi quá tải, **KV cache và tốc độ tính toán chạm trần cùng lúc**: KV 100%, TPOT ~105 ms (vượt SLO 100 ms), hàng chờ tăng mãi. Dự đoán trước đó rằng "tính toán sẽ hết trước bộ nhớ" là **sai**: ở 2,5 req/s KV đã lên 92%.
- Điểm gãy rất gắt: từ 2,5 lên 3,0 req/s, goodput rơi từ 100% xuống 12%.

**Ngưỡng KEDA.** `capacity_report.py` lấy `rate_max` = 2,5 nên ra C max ≈ 29,5 và ngưỡng **22**. Không nên dùng số này:

- Mức 2,5 req/s đã đạt 99% throughput bão hòa, KV 92%. Chỉ cần nhích thêm là sập.
- Theo bảng trên, khi trung bình 22 request đang chạy thì rate đã khoảng 2,4 req/s. Replica 2 cần 5–6 phút mới Ready, không kịp đỡ.

Đề xuất **ngưỡng 10**: lấy mức an toàn 2,0 req/s (C = 1,95 × 6,99 ≈ 13,6) × 0,75 ≈ 10. Theo bảng, concurrency 10 tương ứng khoảng 1,8 req/s, còn ~25% dư trước điểm gãy để chịu tải trong lúc chờ replica 2. **Đã áp dụng** trong `autoscaling/scaledobjects/llama31-8b.yaml` (2026-12-21 12:3x UTC). Ngưỡng cũ 6 scale ở khoảng 1,3 req/s: an toàn nhưng sớm.

### 5.6 Thời gian các thao tác

| Thao tác | Ở nhà | VastAI | Nguyên nhân |
|---|---|---|---|
| `package-model.sh` | 309 s | ~540 s | Ổ và CPU của VM chậm hơn khi build và push 5,4 GB |
| Pull model trên node không có registry | 74 s (LAN) | 635 s | Tailscale chỉ ~51 Mbps |
| Pod vLLM Ready (đã có image) | 59–81 s | ~250–318 s | Capture CUDA graph chậm |

### 5.7 Kịch bản S2: autoscaling theo tải thật

`run-scenario.sh S2`: 9 request đồng thời (1,5 × ngưỡng 6) trong 10 phút, gửi qua gateway, 10:19:31–10:29:41 UTC.

| | VastAI | Ở nhà |
|---|---|---|
| Request / lỗi | 900 / **0** | 746 / 0 |
| TTFT p50 / p95 | 1,67 s / 2,25 s | — / 3,7 s |
| KEDA quyết định scale | **~34 s** (10:19:31 → 10:20:05) | 46 s |
| Pod 2 Ready sau quyết định | **~4 phút 24 s** (→ 10:24:29) | 123 s |
| Request chia node-1 / node-2 | 676 / 230 | — |

**Metric concurrency bị nhiễu khi có 2 replica.** Trong `timeline.csv`, giá trị nhảy 0 ↔ 9 ↔ 18 dù loadgen luôn giữ đúng 9 request. Phía server xử lý 906 request, nên không có nhân đôi. Nguyên nhân là ba yếu tố cộng lại:

1. Loadgen closed-loop gửi theo **đợt đồng bộ**: 9 worker gửi cùng lúc, cùng độ dài, `ignore_eos`, nên kết thúc cùng lúc, mỗi đợt ~6,05 s.
2. EPP chấm điểm cả 9 request dựa trên **cùng một bản metric**, nên dồn cả đợt vào một pod. Các đợt luân phiên giữa hai pod, nhưng lệch (75/25).
3. Prometheus **scrape mỗi pod ở một thời điểm khác nhau**. Recording rule cộng hai mẫu lệch pha, nên ra 0 + 0 hoặc 9 + 9.

Khi chỉ có 1 pod, metric đứng yên ở 9,0. Concurrency tính bằng Little's law trên counter, `sum(rate(vllm:e2e_request_latency_seconds_sum[1m]))`, cho giá trị ổn định 7–10 suốt S2. Hướng cải thiện: dùng counter-based concurrency, hoặc `avg_over_time(...[1m])` cho recording rule. Với traffic thật (thời điểm đến ngẫu nhiên, độ dài khác nhau) hiện tượng này yếu hơn nhiều.

**`4500m/6` trên HPA khi pod 2 chưa Ready là số ảo.** Với `AverageValue`, HPA chia tổng cho **mọi pod của Deployment, kể cả pod chưa Ready**: 9 / 2 = 4,5, trong khi node-1 vẫn gánh cả 9. Ở đây không gây hại vì `max = 2`, nhưng nếu tăng `max` thì HPA sẽ đánh giá thấp tải trong suốt cold start.

### 5.8 Soak test 30 phút (`loadtest/scenarios/soak.sh`)

12 request đồng thời (closed-loop, prompt 100–800 từ, output 64–512 token ngẫu nhiên), qua gateway, 11:47–12:17 UTC. Trạng thái được ghi mỗi 10 giây. Kết quả ở `loadtest/results/2026-12-21-soak/1146/` trên node-1.

| Hạng mục | Kết quả |
|---|---|
| Request / lỗi | **6.918 / 0**. TTFT p50 0,50 s, p95 1,31 s |
| Pod restart thêm | **0** |
| Node NotReady | node-1: 0/156 mẫu, node-2: 0/156 mẫu |
| Mất ping Tailscale | **0/156**. Trung bình 1,6 ms, max 5,0 ms |
| Thiếu replica Ready | 23/156 mẫu, **chỉ trong 5 phút đầu** (cold start khi scale 1 → 2) |
| Pod chưa ready khác | Chỉ trong 5 phút đầu: cloudflared cũ (trước khi sửa http2), loadgen khởi động, vLLM cũ đang tắt và mới đang lên. **Từ 11:52, suốt 25 phút còn lại: không có** |
| Sự kiện Warning | 9 `Unhealthy`: 5 là probe của pod vLLM lúc khởi động, 3 là cloudflared (cũ và mới), 1 `node-exporter` readiness timeout. 1 `FailedScheduling`: pod vLLM mới phải chờ GPU vì pod cũ trên node-2 còn đang tắt (grace 120 s) |

Độ trễ theo từng 5 phút:

| Phút | Request | TTFT TB / max | E2E TB | Replica Ready |
|---|---|---|---|---|
| 0–5 | 793 | 0,61 s / 4,70 s | 4,6 s | 1 → 2 (lên ở phút ~4,5) |
| 5–10 | 1.237 | 0,61 s / 2,29 s | 2,9 s | 2 |
| 10–15 | 1.235 | 0,60 s / 2,13 s | 2,9 s | 2 |
| 15–20 | 1.215 | 0,60 s / 2,30 s | 3,0 s | 2 |
| 20–25 | 1.223 | 0,57 s / 1,82 s | 2,9 s | 2 |
| 25–30 | 1.215 | 0,61 s / 2,54 s | 3,0 s | 2 |

Nhận xét:

- **Trong 30 phút: không sập, không restart, không NotReady, không đứt Tailscale, không request lỗi.** Độ trễ ổn định suốt bài, không có dấu hiệu xấu dần theo thời gian (rò rỉ bộ nhớ, KV phân mảnh…).
- Khi scale từ 1 lên 2 lúc đang có tải, **không request nào lỗi**, chỉ chậm hơn: E2E 4,6 s so với 2,9 s. Đó là giá của cold start ~4,5 phút.
- Pod vLLM mới phải chờ pod cũ tắt hẳn (grace 120 s) mới có GPU. Nếu KEDA giảm rồi lại tăng ngay, thời gian chờ còn dài thêm.
- **Giới hạn:** 30 phút chưa đủ để kết luận về độ bền nhiều giờ, và trong bài **không có lần đứt mạng nào**, nên chưa kiểm chứng được hệ thống phản ứng thế nào khi đứt. Muốn biết chắc thì chủ động gây lỗi: ví dụ chạy soak rồi `tailscale down` trên node-2 trong 60 s và 6 phút, xem request lỗi bao lâu và có tự hồi phục không.
- Bản đầu của `soak.sh` đếm nhầm "pod chưa ready" (156/156), vì cột trạng thái pod có dấu phẩy làm lệch CSV. Đã sửa, số ở bảng trên là số đếm lại cho đúng.

### 5.9 Điểm chết: đường vào của request nằm ở node-2

Kiểm tra vị trí pod sau khi deploy:

| Chặng | Thành phần | Node |
|---|---|---|
| Cửa vào internet | cloudflared (tunnel API) | node-2, đã sang node-1 sau khi redeploy để sửa http2 |
| Gateway | Envoy proxy `envoy-llm-serving-llm-gateway-…` | **node-2** |
| Chọn pod | EPP `llama31-8b-epp` | **node-2** |
| Rate limit, DNS | Redis, envoy-ratelimit, CoreDNS | node-1 |
| Giao diện | Open WebUI, Grafana | **node-2** |
| vLLM | replica 1 / replica 2 | node-1 / node-2 |

- Repo (cả bản gốc) **không ghim vị trí** cho cloudflared, Envoy, EPP, Open WebUI, Grafana. Chỉ registry và Job loadtest được ghim. Scheduler tự xếp, và lần này nhiều thành phần rơi vào node-2.
- Hệ quả khi **chỉ đứt Tailscale**: Envoy và EPP ở node-2 không gọi được vLLM, Redis hay CoreDNS ở node-1, nên **toàn bộ hệ thống ngừng phục vụ dù node-1 còn sống**.
- Khi **node-2 tắt hẳn**: sau khoảng 5 phút (toleration `unreachable` 300 s), Kubernetes dựng lại các pod trên node-1. Trong lúc đó không phục vụ được, và URL quick tunnel đổi.
- Kể cả khi đường vào nằm ở node-1, sau lúc đứt vẫn có khoảng ~40 s (thời gian chờ node bị đánh dấu NotReady) mà request gửi sang vLLM ở node-2 có thể lỗi.
- **Đã sửa:** ghim theo nhãn `node-role.kubernetes.io/control-plane: "true"` (không dùng tên máy, để đổi máy không phải sửa):
  - `platform/cloudflared/cloudflared.yaml`, `serving/open-webui/tunnel.yaml`, `serving/open-webui/open-webui.yaml`, `serving/inference-pool/epp.yaml`, `platform/redis/redis.yaml`: `nodeSelector` trong pod template.
  - `serving/gateway/gateway.yaml`: `EnvoyProxy.spec.provider.kubernetes.envoyDeployment.pod.nodeSelector`.
  - `platform/kube-prometheus-stack/values.yaml`: `grafana.nodeSelector`.
  - PVC của Open WebUI (local-path) nằm ở node-2 nên phải xoá và tạo lại ở node-1. Lúc đó chưa có tài khoản nào (0 user) nên không mất dữ liệu. **Nếu đã có dữ liệu thì phải sao lưu `webui.db` trước.**
  - Sau khi apply: cloudflared, Envoy proxy, EPP, Redis, envoy-ratelimit, Open WebUI, Grafana đều ở node-1. Node-2 chỉ còn vLLM replica 2 (cùng DaemonSet hệ thống). Smoke test 4/4 PASS qua gateway và qua URL public.
  - Lưu ý: `kubectl port-forward` mở trước lúc pod Envoy bị thay sẽ bám vào pod cũ và chết. Mở lại port-forward là được.
  - Chưa ghim: Envoy Gateway controller, KEDA admission webhook, CoreDNS (k3s quản lý). Chúng không nằm trên đường đi của request: đứt node-2 chỉ ảnh hưởng tới việc đổi cấu hình, không ảnh hưởng tới request đang phục vụ.

### 5.10 Lần thử đứt mạng đầu tiên (2026-12-21, chưa đạt mục tiêu)

Mục tiêu: cắt Tailscale của node-2 **trong lúc có tải** (60 giây, rồi 6 phút) để xem node-1 có tự gánh request không. Script: `loadtest/scenarios/fault-tailscale.sh` (bản đã sửa). Kết quả ở `loadtest/results/2026-12-21-fault/1240/` (chỉ lưu ở máy điều khiển, thư mục `loadtest/results/` không đưa lên git).

- **Lỗi script:** bản đầu dùng `cd … && nohup … &` nên lệnh SSH khởi động soak đợi tới lúc soak chạy xong. Vì vậy soak (12:40–13:20 UTC) chạy trước, còn hai lần cắt (13:23–13:24 và 13:28–13:34) diễn ra lúc **không có tải**. Bản trong repo đã sửa: chỉ nền hoá lệnh `nohup` trong `{ … & }`.
- **Phần soak (thành thêm một soak 40 phút, CONC 12, ngưỡng 10):** 9.225 request, 1 lỗi 503 `upstream connect error` lúc 12:52:01. Thời điểm này nhiều khả năng trùng lúc replica 2 vào hoặc ra khỏi pool, nhưng chưa kiểm tra. TTFT p50 0,51 s, p95 1,29 s. 0 restart, Tailscale không mất gói nào (ping trung bình 1,9 ms).
- **Phần cắt mạng khi không có tải:** lần cắt 6 phút bắt đầu 13:28:07. Khoảng 5 phút sau thì `TaintManagerEviction` đánh dấu xoá các pod ở node-2, gồm vLLM replica 2, envoy-gateway controller, cert-manager, prometheus-operator và kube-state-metrics. Nối mạng lại lúc 13:34:07, node-2 Ready lại khoảng 13:34. Luật DROP gỡ sạch.
- **Chưa đo được:** số request lỗi trong lúc cắt, thời gian EPP bỏ pod ở node-2 ra khỏi pool, và thời gian replica 2 khởi động lại sau khi bị đuổi.

**Ổ đĩa node-1 đã lên 85% (còn trống 11,08 GiB / 72,5 GiB)** sau khi Open WebUI chuyển sang node-1 (image 1,6 GB, giải nén khoảng 4 GB). Kubelet báo `ImageGCFailed` và `FreeDiskSpaceFailed` vì mọi image đều đang được dùng. Mặc định, kubelet đuổi pod khi `imagefs.available` dưới 15%, nghĩa là chỉ còn khoảng 200 MB. Chưa kiểm tra xem cấu hình kubelet của k3s có đổi mức này không. Đã xoá image không dùng, apt cache và journal nhưng không lấy lại được bao nhiêu. **Trước lần chạy sau phải xử lý một trong hai cách:**
- xoá phần mềm đi kèm template VastAI không dùng tới: `/opt/blender-5.0.0-linux-x64` (1,2 GB) và `/opt/wine-staging` (1,5 GB). Không xoá `/opt/selkies-gstreamer` vì đó là desktop từ xa;
- hoặc hạ `eviction-hard` của kubelet trong cấu hình k3s (phải restart k3s).

Chạy lại (từ máy điều khiển, sau khi đã xử lý ổ đĩa):
```bash
SSH1="ssh -p <ssh_port_1> root@<ip_public>" SSH2="ssh -p <ssh_port_2> root@<ip_public>" \
  bash loadtest/scenarios/fault-tailscale.sh
```

### 5.11 Chưa kiểm chứng được

1. **Phản ứng khi đứt mạng trong lúc có tải:** đường vào đã ghim về node-1, nhưng lần thử đầu cắt mạng lúc không có tải (xem 5.10).
2. **Soak nhiều giờ:** mới chạy 30 phút và 40 phút.
3. **Kịch bản S3–S6:** chưa chạy (giảm replica khi hết tải, dao động quanh ngưỡng, stream dài lúc giảm replica, tắt Prometheus).
4. **EPP so với ClusterIP:** chưa chạy inference-perf.
5. **Ngưỡng 10:** đã áp dụng, chưa chạy S2/S4 với ngưỡng mới (S2 với ngưỡng 10 sẽ giữ 15 request đồng thời).
6. **Rút ngắn cold start:** chưa thử giảm số kích thước CUDA graph cần capture.

Thứ tự nên làm: (0) xử lý ổ đĩa node-1; (1) chạy lại `fault-tailscale.sh`; (2) chạy S2, S4 với ngưỡng 10; (3) thử rút ngắn cold start.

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
