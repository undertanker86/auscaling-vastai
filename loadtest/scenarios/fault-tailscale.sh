#!/usr/bin/env bash
# Bài thử đứt mạng: chạy soak trên node-1, trong lúc có tải thì cắt Tailscale của node-2 hai lần
# (CUT_A giây rồi CUT_B giây), để xem node-1 có tự gánh request không và node-2 nhập lại cụm thế nào.
# Chạy từ máy điều khiển (máy có SSH vào cả hai node), không chạy trên node.
#
# Usage: SSH1="ssh -p <port1> root@<ip>" SSH2="ssh -p <port2> root@<ip>" bash fault-tailscale.sh
#   CUT_A, CUT_B   thời lượng hai lần cắt (giây), mặc định 60 và 360 (360 > 300 s toleration → pod bị đuổi)
#   GAP            thời gian chờ hồi phục giữa hai lần cắt (giây), mặc định 240
#   DURATION       thời lượng soak (giây), mặc định 2400
#   REPO           đường dẫn repo trên node-1, mặc định /root/auscaling-vastai
#
# Cắt mạng bằng iptables DROP trên giao diện tailscale0 của node-2 (SSH qua cổng VastAI không bị ảnh hưởng).
# Lệnh cắt chạy bằng systemd-run trên chính node-2 và tự gỡ khi hết giờ, nên mất SSH giữa chừng vẫn tự nối lại.
# Mốc thời gian cắt/nối ghi ở /root/netcut.log trên node-2 và trong file events.log ở thư mục kết quả.
set -uo pipefail
: "${SSH1:?Đặt SSH1, ví dụ SSH1=\"ssh -p 12345 root@1.2.3.4\"}"
: "${SSH2:?Đặt SSH2}"
CUT_A="${CUT_A:-60}"; CUT_B="${CUT_B:-360}"; GAP="${GAP:-240}"; DURATION="${DURATION:-2400}"
REPO="${REPO:-/root/auscaling-vastai}"
OPTS="-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15"
OUT="loadtest/results/$(date -u +%F)-fault/$(date -u +%H%M)"
LOCAL_LOG="$(mktemp)"
ev() { echo "$(date -u +%FT%TZ) $*" | tee -a "$LOCAL_LOG"; }
s1() { $SSH1 $OPTS "$@"; }
s2() { $SSH2 $OPTS "$@"; }

# Khởi động soak tách hẳn khỏi phiên SSH. Chỉ nền hoá lệnh nohup trong { }: nếu viết "cd … && nohup … &" thì cả
# chuỗi bị nền hoá, giữ stdout của SSH và lệnh SSH đợi tới lúc soak xong (lỗi của lần chạy 2026-12-21 12:40).
s1 "cd $REPO && { OUT=$OUT DURATION=$DURATION INTERVAL=5 nohup bash loadtest/scenarios/soak.sh > $REPO/$OUT.out 2>&1 < /dev/null & }" ||
  { echo "Không khởi động được soak" >&2; exit 1; }
ev "soak bắt đầu, kết quả ở node-1:$REPO/$OUT"

# Đợi HPA lên 2 replica và cả hai Ready (cold start khoảng 5 phút), rồi chạy ổn định 2 phút
for _ in $(seq 1 60); do
  r=$(s1 "kubectl -n llm-serving get deploy llama31-8b-predictor -o jsonpath='{.spec.replicas}/{.status.readyReplicas}'" 2>/dev/null)
  ev "replicas spec/ready=$r"; [[ $r == 2/2 ]] && break; sleep 15
done
[[ $r == 2/2 ]] || ev "CẢNH BÁO: chưa đủ 2 replica Ready, vẫn cắt mạng"
sleep 120

cut() {  # $1 tên, $2 giây
  s2 "systemd-run --unit=netcut-$1-\$(date +%s) --collect sh -c '
    iptables -I INPUT -i tailscale0 -j DROP; iptables -I OUTPUT -o tailscale0 -j DROP
    echo \$(date -u +%FT%TZ) CUT $1 >> /root/netcut.log
    sleep $2
    iptables -D INPUT -i tailscale0 -j DROP; iptables -D OUTPUT -o tailscale0 -j DROP
    echo \$(date -u +%FT%TZ) RESTORE $1 >> /root/netcut.log'" && ev "CUT $1 ${2}s"
}
cut A "$CUT_A"; sleep $((CUT_A + GAP))
cut B "$CUT_B"; sleep $((CUT_B + 20))

s2 "tail -4 /root/netcut.log; echo luật DROP còn lại: \$(iptables -S | grep -c -- '-i tailscale0 -j DROP\|-o tailscale0 -j DROP')" |
  sed 's/^/node-2: /' | tee -a "$LOCAL_LOG"
s1 "cat > $REPO/$OUT/events.log" < "$LOCAL_LOG"
ev "xong phần cắt mạng; soak chạy tiếp tới hết DURATION, tổng hợp ở $REPO/$OUT/summary.txt"
rm -f "$LOCAL_LOG"
