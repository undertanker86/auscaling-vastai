#!/usr/bin/env bash
# Soak test: giữ tải liên tục qua gateway trong DURATION giây, cứ INTERVAL giây ghi lại trạng thái node, pod,
# đường Tailscale tới node-2 và số replica. Cuối cùng tổng hợp: số restart, các lần NotReady, request lỗi.
# Chạy trên node server, đứng ở thư mục gốc repo. Ctrl-C để dừng sớm (vẫn tổng hợp phần đã chạy).
#
# Usage: soak.sh                         # 30 phút, 12 request đồng thời
#        DURATION=10800 CONC=12 soak.sh   # 3 tiếng
#   DURATION   thời gian tải (giây), mặc định 1800
#   CONC       số request đồng thời (closed-loop), mặc định 12 = 2 replica × ngưỡng 6
#   INTERVAL   chu kỳ ghi trạng thái (giây), mặc định 10
#   PEER_IP    IP Tailscale của node-2 để đo đường truyền, mặc định 100.114.91.111
set -uo pipefail

DURATION="${DURATION:-1800}"
CONC="${CONC:-12}"
INTERVAL="${INTERVAL:-10}"
PEER_IP="${PEER_IP:-100.114.91.111}"
NS=llm-serving
KEY_SECRET="${KEY_SECRET:-loadtest-api-key}"
BASE_URL="${BASE_URL:-http://llm-gateway-envoy.envoy-gateway-system.svc}"
DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${OUT:-loadtest/results/$(date +%F)-soak/$(date +%H%M)}"
JOB=loadgen-soak

mkdir -p "$OUT"
kubectl -n "$NS" get secret "$KEY_SECRET" >/dev/null || { echo "Thiếu Secret $KEY_SECRET" >&2; exit 1; }
kubectl -n "$NS" get job "$JOB" >/dev/null 2>&1 && { echo "Job $JOB đang chạy, xoá trước nếu muốn chạy lại" >&2; exit 1; }

log() { echo "[$(date +%T)] $*" | tee -a "$OUT/summary.txt"; }

# Ảnh chụp số restart lúc bắt đầu, để cuối bài tính phần tăng thêm
restarts() {
  kubectl get pods -A --no-headers -o custom-columns='NS:.metadata.namespace,POD:.metadata.name,R:.status.containerStatuses[*].restartCount' 2>/dev/null |
    awk '{n=split($3,a,","); s=0; for(i=1;i<=n;i++) s+=a[i]; print $1"/"$2, s}' | sort
}
restarts > "$OUT/restarts_before.txt"
START_TS=$(date -u +%FT%TZ)

cleanup() {
  [[ -n ${MON_PID:-} ]] && kill "$MON_PID" 2>/dev/null
  kubectl -n "$NS" logs "job/$JOB" > "$OUT/loadgen.log" 2>/dev/null
  kubectl -n "$NS" delete job "$JOB" --ignore-not-found --wait=false >/dev/null
  kubectl -n "$NS" delete configmap loadgen-soak --ignore-not-found >/dev/null
  report
}

# ---------- Theo dõi ----------
monitor() {
  echo "time,node1,node2,peer_ping_ms,replicas_spec,replicas_ready,hpa_metrics,predictor_pods,not_ready_pods" > "$OUT/timeline.csv"
  while true; do
    nodes=$(kubectl get nodes --no-headers -o custom-columns='N:.metadata.name,R:.status.conditions[?(@.type=="Ready")].status' 2>/dev/null)
    n1=$(awk '$1=="llm-node-1"{print $2}' <<<"$nodes"); n2=$(awk '$1=="llm-node-2"{print $2}' <<<"$nodes")
    ping_ms=$(ping -c1 -W2 "$PEER_IP" 2>/dev/null | sed -n 's/.*time=\([0-9.]*\).*/\1/p'); ping_ms=${ping_ms:-LOST}
    spec=$(kubectl -n "$NS" get deploy llama31-8b-predictor -o jsonpath='{.spec.replicas}' 2>/dev/null)
    ready=$(kubectl -n "$NS" get deploy llama31-8b-predictor -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    metrics=$(kubectl -n "$NS" get hpa keda-hpa-llama31-8b \
      -o jsonpath='{range .status.currentMetrics[*]}{.external.current.averageValue}{.external.current.value} {end}' 2>/dev/null)
    pods=$(kubectl -n "$NS" get pod -l serving.kserve.io/inferenceservice=llama31-8b --no-headers \
      -o custom-columns='N:.spec.nodeName,R:.status.containerStatuses[*].ready,C:.status.containerStatuses[*].restartCount' 2>/dev/null |
      awk '{gsub(",", "+", $2); gsub(",", "+", $3); printf "%s:%s:r%s ", $1, $2, $3}')  # không để dấu phẩy lọt vào CSV
    # Mọi pod trong cụm đang Running nhưng có container chưa ready, hoặc không ở trạng thái Running/Completed
    bad=$(kubectl get pods -A --no-headers 2>/dev/null |
      awk '{split($3,a,"/"); if (($4!="Running" && $4!="Completed") || ($4=="Running" && a[1]!=a[2])) printf "%s/%s(%s %s) ", $1, $2, $3, $4}')
    echo "$(date +%FT%T),${n1:-?},${n2:-?},$ping_ms,${spec:-},${ready:-0},${metrics% },${pods% },${bad% }" >> "$OUT/timeline.csv"
    sleep "$INTERVAL"
  done
}

# ---------- Tổng hợp ----------
report() {
  log "===== TỔNG HỢP (bắt đầu $START_TS) ====="
  restarts > "$OUT/restarts_after.txt"
  log "Pod restart thêm trong lúc chạy:"
  join "$OUT/restarts_before.txt" "$OUT/restarts_after.txt" -a2 -e0 -o 0,1.2,2.2 |
    awk '$3>$2 {printf "  %s: +%d\n", $1, $3-$2; f=1} END {if(!f) print "  không có"}' | tee -a "$OUT/summary.txt"
  log "Node NotReady, mất Tailscale, pod chưa ready (số lần ghi nhận / tổng số mẫu):"
  awk -F, 'NR>1 {t++; if($2!="True") a++; if($3!="True") b++; if($4=="LOST") c++; if($6<$5) d++; if($9!="") e++}
    END {printf "  node-1 NotReady: %d/%d\n  node-2 NotReady: %d/%d\n  ping Tailscale mất: %d/%d\n  predictor thiếu replica Ready: %d/%d\n  có pod chưa ready trong cụm: %d/%d\n", a,t,b,t,c,t,d,t,e,t}' \
    "$OUT/timeline.csv" | tee -a "$OUT/summary.txt"
  awk -F, 'NR>1 && $4!="LOST" {n++; s+=$4; if($4>m) m=$4} END {if(n) printf "  ping Tailscale: trung bình %.1f ms, max %.1f ms\n", s/n, m}' \
    "$OUT/timeline.csv" | tee -a "$OUT/summary.txt"
  log "Request (loadgen):"
  awk -F, '$1 ~ /^[0-9]/ {n++; if($4!=1) {e++; err[$3" "$7]++}} END {printf "  tổng %d, lỗi %d\n", n, e; for(k in err) printf "    %s: %d\n", k, err[k]}' \
    "$OUT/loadgen.log" | tee -a "$OUT/summary.txt"
  grep -E '^\{' "$OUT/loadgen.log" | tee -a "$OUT/summary.txt" >/dev/null
  # Event chỉ giữ ~1 giờ: chạy dài hơn thì xem timeline.csv là chính
  log "Sự kiện Warning còn lưu trong cụm (theo REASON), chi tiết ở $OUT/events.txt:"
  kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp > "$OUT/events.txt" 2>/dev/null
  tail -n +2 "$OUT/events.txt" | awk '{print $4}' | sort | uniq -c | sort -rn | head | sed 's/^/  /' | tee -a "$OUT/summary.txt"
  log "Kết quả ở $OUT"
}

trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------- Tải ----------
# Closed-loop CONC worker, độ dài prompt/output ngẫu nhiên để các worker không chạy đồng bộ theo đợt
kubectl -n "$NS" create configmap loadgen-soak --from-file="$DIR/loadgen.py" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $JOB
  labels: { app.kubernetes.io/part-of: llm-serving, app.kubernetes.io/component: loadtest }
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      nodeSelector: { kubernetes.io/hostname: llm-node-1 }
      containers:
        - name: loadgen
          image: vllm/vllm-openai:v0.31.0
          command: [python3, /scripts/loadgen.py, "--profile", "$DURATION:$CONC",
                    "--max-tokens-range", "64:512", "--prompt-words-range", "100:800"]
          env:
            - { name: BASE_URL, value: "$BASE_URL" }
            - name: API_KEY
              valueFrom: { secretKeyRef: { name: $KEY_SECRET, key: key } }
            - { name: NVIDIA_VISIBLE_DEVICES, value: void }
          resources:
            requests: { cpu: 200m, memory: 256Mi }
            limits: { cpu: "1", memory: 1Gi }
          volumeMounts: [{ name: scripts, mountPath: /scripts }]
      volumes: [{ name: scripts, configMap: { name: loadgen-soak } }]
EOF
log "Soak bắt đầu: $CONC request đồng thời trong $DURATION giây, ghi trạng thái mỗi $INTERVAL giây"
monitor & MON_PID=$!

kubectl -n "$NS" wait --for=condition=complete "job/$JOB" --timeout=$((DURATION + 900))s >/dev/null ||
  log "Job không complete trong thời gian chờ: kubectl -n $NS describe job/$JOB"
log "Hết tải"
