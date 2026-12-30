# Hindsight Self-Host — Playbook vận hành

Tài liệu để **vận hành** server Hindsight (agent memory của Vectorize) trên
`hieu@100.77.187.94`, cùng máy với Multica và Omnigent. Dùng chung khuôn với
`Setup-Multica/server-setup/RUNBOOK.md` và `Setup-Omnigent/docs/RUNBOOK.md`.

Kết nối agent trên máy dev (Claude Code, Codex, …) vào Hindsight qua MCP:
xem `workstation/` (đang làm ở PR khác trong cùng repo) — không lặp lại ở đây.
---

## 1. Kiến trúc trong 1 phút

```
        INTERNET                        UBUNTU 100.77.187.94  (~/hindsight)
 agent/MCP ─► hindsight-api.…dev ─┐    ┌───────────────────────────────────┐
 browser   ─► hindsight.…dev ───┐ │    │ cloudflared-hindsight (QUIC, out) │
                                │ │    │   │                               │
            Cloudflare edge ────┴─┴───►│   ├─► 127.0.0.1:8888  hindsight   │
             (Access trước UI)         │   └─► 127.0.0.1:9999  hindsight   │
                                       │        (API + UI, 1 container)    │
                                       │        postgres (pgvector)        │
                                       │   KHÔNG mở port inbound nào       │
                                       └───────────────────────────────────┘
```

| Thành phần | Ở đâu | Ghi chú |
|---|---|---|
| 2 container | server, project `hindsight` (`hindsight-hindsight-1`, `hindsight-db-1`) | `hindsight` (API :8888 + UI :9999 trong 1 image), `db` (pgvector/pgvector) |
| `cloudflared-hindsight` | server, systemd **user** service, binary host (không phải trong Docker) | không cần sudo, có linger |
| Config | `~/hindsight/server-setup` (git) | = thư mục này |
| Repo | `github.com/tkhieu/Setup-Hindsight` (private) | |
| Dữ liệu persistent | volume `hindsight_pgdata` (Postgres), `hindsight_chatgpt_credentials` (OAuth) | attachment lưu native trong Postgres (BYTEA); volume `hindsight_hf_cache` cũ có thể dọn sau khi đã kiểm chứng |

**Vì sao không cần checkout upstream riêng:** Hindsight không có file
`docker-compose.yaml` cần sửa tại chỗ như Multica/Omnigent — `compose.yaml`
ở đây là compose của chính chúng ta, viết dựa theo ví dụ `external-pg` chính
thức của Vectorize (đã đối chiếu với source tag `v1.1.0`), cộng thêm:
bind `127.0.0.1`, bật xác thực API key, log rotation,
healthcheck.

**Tài nguyên/model:** image `hindsight:1.1.0-slim` vẫn phục vụ API :8888 và UI
:9999, nhưng không mang model ML local. `chatgpt` vẫn là LLM mặc định qua OAuth
(model mặc định `gpt-6-luna`). Embedding dùng OpenAI `text-embedding-3-small`
(1536 chiều) qua project API key **riêng**; `rrf` giữ thứ tự fusion, không gọi
cross-encoder. Vì bỏ neural reranking, độ chính xác thứ hạng có thể khác;
kiểm tra các truy vấn recall thực tế sau khi chuyển. Key OpenAI có chi phí theo
token embedding, gồm cả lần re-embed toàn bộ dữ liệu; đặt ngân sách/alert nhỏ.
---

## 2. Truy cập

| Đường | URL / lệnh | Dùng khi |
|---|---|---|
| API (agents/MCP) | https://hindsight-api.hieutk.dev | header `Authorization: Bearer <HINDSIGHT_API_TENANT_API_KEY>` |
| UI | https://hindsight.hieutk.dev | login bằng `HINDSIGHT_CP_ACCESS_KEY` — **đặt Cloudflare Access trước hostname này** (Zero Trust → Access → Applications), access key không phải là lớp bảo vệ duy nhất |
| Admin | `ssh hieu@100.77.187.94` → `cd ~/hindsight/server-setup` | chạy `bin/hs` |
| Break-glass | `ssh -L 8888:127.0.0.1:8888 -L 9999:127.0.0.1:9999 hieu@100.77.187.94` | khi Cloudflare hỏng |

Hai secret khác nhau, đừng nhầm:

- `HINDSIGHT_API_TENANT_API_KEY` — API key cho agent/MCP/HTTP client, dùng
  được ở mọi endpoint `/v1/...` và `/mcp`.
- `HINDSIGHT_CP_ACCESS_KEY` — mật khẩu đăng nhập UI (control plane), hoàn
  toàn tách biệt. UI dùng chính API key ở trên (qua
  `HINDSIGHT_CP_DATAPLANE_API_KEY`, set giống nhau trong `compose.yaml`) để
  tự gọi API cho chính nó — không phải thứ bạn gõ khi login.

### Audit log

Server mặc định bật audit logging (`HINDSIGHT_API_AUDIT_LOG_ENABLED=true`
trong `base.env`), ghi lại request + response body của các thao tác ghi
(retain/recall/reflect, đổi config bank, v.v.) vào bảng `audit_log`. Vì
chứa cả nội dung request/response, bảng này phình theo lượng dùng — cùng
Postgres được backup lên R2 (mục 5), nên retention được chặn ở 14 ngày
(`HINDSIGHT_API_AUDIT_LOG_RETENTION_DAYS=14`) thay vì giữ vĩnh viễn.

Áp dụng thay đổi retention trên server (chạy từ `~/hindsight/server-setup`):

1. Kết thúc điều tra đợt `batch_retain` ngày 7–11/12 trước: các dòng audit cũ
   là bằng chứng và sẽ bị xoá khi retention mới có hiệu lực.
2. Tạo backup mới bằng `bin/backup.sh pre-audit-retention` và xác nhận script
   báo `Backup done` cùng đường dẫn dump. Script kiểm tra cấu trúc và gzip
   trước khi công bố dump; xem mục 5. Chạy thêm `bin/backup-r2.sh 6h` nếu cần
   bản ngoài server và xác nhận dòng `done` sau upload.
3. Sau khi PR được merge, chạy `git pull --ff-only`, rồi
   `bin/hs up -d --no-deps --force-recreate hindsight` để nạp `base.env` mới.
   Recreate chỉ container `hindsight`, gây gián đoạn API/UI ngắn; sau đó chạy
   `bin/hs ready` và xem `bin/hs ps`.
4. Kiểm tra dòng audit cũ nhất bằng truy vấn chỉ đọc (nếu bảng trống, kết quả
   là `NULL`):

   ```sh
   bin/hs exec -T db psql -U hindsight_user -d hindsight_db \
     -c 'SELECT MIN(started_at) AS oldest_audit_row FROM audit_log;'
   ```

   Chạy lại để xác nhận dòng cũ nhất không còn quá 14 ngày; thời điểm và tần
   suất sweep của Hindsight 1.3.3 chưa được xác minh từ source upstream.

Xoá audit row là vĩnh viễn trừ khi khôi phục từ backup. Dump về sau nhỏ đi,
nhưng xoá row không trả dung lượng đĩa đã cấp phát về cho OS.

Xem log:

- **UI**: bank → **Configuration → Audit Logging**.
- **API**:
  ```sh
  printf 'header = "Authorization: Bearer %s"\n' "$HINDSIGHT_API_TENANT_API_KEY" \
    | curl -K - "https://hindsight-api.hieutk.dev/v1/default/banks/<bank_id>/audit-logs"
  ```
  (`-K -` đọc header từ stdin, tránh lộ key qua `ps`/argv — xem mục 10.)

Tắt audit cho riêng một bank (giữ bật mặc định ở server) qua UI toggle ở
trên, hoặc qua config API của bank đó — không cần sửa `base.env`/restart.

---

## 3. Lệnh hằng ngày

Chạy trên server, trong `~/hindsight/server-setup`:

| Việc | Lệnh |
|---|---|
| Trạng thái | `bin/hs ps` |
| Health check | `bin/hs ready` |
| Log | `bin/hs logs -f hindsight` |
| **Áp dụng đổi env** | `bin/hs up -d` |
| Backup tay | `bin/backup.sh` |
| Smoke test (tạo bank, retain, recall) | `bin/smoke.sh` |
| Cloudflare tunnel | `systemctl --user status cloudflared-hindsight` |
| Lịch backup/drill | `systemctl --user list-timers 'hindsight-backup@*' hindsight-restore-drill.timer` |

> ⚠️ **`bin/hs restart` KHÔNG đọc lại env.** Đổi `base.env`/`secrets.env` thì
> luôn dùng `bin/hs up -d`. Container restart, config cũ giữ nguyên — lỗi im
> lặng giống hệt Multica (xem RUNBOOK §8 bên đó).

### Thời hạn `reflect` trên server

Hindsight 1.2.3 đọc `HINDSIGHT_API_REFLECT_WALL_TIMEOUT` (giây) từ env khi
khởi động API; mặc định upstream là 300s. `base.env` đặt 840s và
`compose.yaml` truyền giá trị đó vào container `hindsight`. Ngày 2026-11-25,
seed repo Setup-Omnigent đã hai lần gặp lỗi server `Reflect operation timed
out after 300 seconds` dù dùng `budget: "low"`. Giới hạn 840s chừa 60s trước
`HINDSIGHT_SEED_HTTP_TIMEOUT=900` của client qua SSH forward. URL công khai
qua Cloudflare vẫn có thể trả HTTP 524 sau khoảng 100s; seed dài phải dùng
SSH forward theo RUNBOOK §1. LLM timeout (mặc định 30s cho mỗi call reflect)
và DB statement timeout (mặc định 600s cho mỗi statement) là giới hạn riêng,
không phải hạn tổng cho cả reflect.

Sau khi cập nhật checkout trên server, chọn lúc ít người/agent dùng API và
đợi seed, backup, restore, upgrade đang chạy hoàn tất. Phối hợp với người
đang seed từ máy client: `pgrep` trên server không thấy process seed qua SSH
forward ở máy khác. Kiểm tra khoá vận hành như cảnh báo `shm_size` ở §6,
rồi áp dụng riêng service API:

```bash
ssh hieu@100.77.187.94 'lslocks --output PID,COMMAND,PATH | grep -F .ops.lock || true'
# Có PID liên quan -> đợi công việc đó xong trước khi áp dụng.
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/hs up -d --no-deps hindsight'
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/hs ps && bin/hs ready'
```

`up -d --no-deps hindsight` tạo lại container API để đọc env mới, không tạo
lại `db`; `bin/hs restart` không đủ. API gián đoạn ngắn khi container cũ dừng
và container mới khởi động; request đang chạy (gồm seed) có thể lỗi. Lệnh
`bin/hs` vẫn kiểm tra credential và có thể bảo đảm service
`chatgpt-volume-init` đã hoàn tất trước khi khởi động API.

### Đổi tên Compose project từ `server-setup` (một lần)

Chạy sau khi cập nhật repo trên server, **trước** lệnh `bin/hs up -d` đầu
tiên với compose mới. Project cũ trùng tên với OneAIHub; kiểm tra dry run
trước, rồi chạy migration có chủ đích:

```bash
cd ~/hindsight/server-setup
bin/migrate-project-name.sh --dry-run
bin/migrate-project-name.sh --yes
bin/hs ps
bin/hs ready
bin/smoke.sh
bin/restore-db.sh --drill r2:latest
docker ps --format '{{.Names}}'
```

Hai container mới phải có tên `hindsight-*`; các container OneAIHub vẫn
chạy. Script backup DB trước khi dừng đúng hai container cũ, sao chép ba
volume, chờ `/health`, giữ nguyên volume cũ và network `server-setup_default`.
**Không bao giờ dùng `--remove-orphans`** với project `server-setup` vì sẽ
xóa container của OneAIHub.

Nếu cần quay lại: kiểm tra label `com.docker.compose.project.working_dir`
của `hindsight-db-1` và `hindsight-hindsight-1` trỏ tới thư mục này; chỉ
`docker stop` rồi `docker rm` đúng hai container đó. Sau đó chạy
`COMPOSE_PROJECT_NAME=server-setup bin/hs up -d` và
`COMPOSE_PROJECT_NAME=server-setup bin/hs ready`. Không dùng `compose down`.
Sau khi đã xác minh bản mới và backup, dọn ba volume cũ bằng đúng lệnh:

```bash
docker volume rm server-setup_pgdata server-setup_hf_cache server-setup_chatgpt_credentials
```

Không xóa volume `server-setup_hub-db-data`,
`server-setup_hub-db-timescale-data` hay network `server-setup_default`.
---

## 4. Cài lần đầu (một lần)

### 4.1 Clone + bootstrap

```bash
ssh hieu@100.77.187.94
mkdir -p ~/hindsight && cd ~/hindsight
git clone git@github.com:tkhieu/Setup-Hindsight.git .
git pull --ff-only
cd server-setup
bin/bootstrap.sh
```

`bootstrap.sh` tự sinh `HINDSIGHT_DB_PASSWORD`, `HINDSIGHT_API_TENANT_API_KEY`,
`HINDSIGHT_CP_ACCESS_KEY` (bằng `openssl rand -hex 32`) vào `secrets.env`
(chmod 600); nếu file đã tồn tại, script điền các secret tự sinh còn thiếu hoặc trống.
Lần đầu với `chatgpt`, `bootstrap.sh`
nhắc cài credential và dừng trước khi khởi động API. Làm §4.2 rồi chạy lại
`bin/bootstrap.sh` (giữ nguyên secret đã sinh).

Chạy xong, `bootstrap.sh` tự `pull` + `up -d` + chờ `/health`. API key và
UI password nằm trong `secrets.env`; script không in giá trị. **Backup
`secrets.env` ra ngoài server ngay**
(password manager / máy khác) — mất `HINDSIGHT_API_TENANT_API_KEY` nghĩa là
phải cấp lại key cho mọi agent/MCP client đang dùng.

### 4.2 Đăng nhập ChatGPT trên máy dev

Không cài Python package toàn hệ thống. Máy dev có `uvx`; ép Python 3.11
vì dependency ONNX của v1.1.0 chưa hỗ trợ Python 3.15:

```bash
uvx --python 3.11 --from hindsight-api-slim==1.1.0 hindsight-admin chatgpt login
uvx --python 3.11 --from hindsight-api-slim==1.1.0 hindsight-admin chatgpt status
```

Browser quay về `http://127.0.0.1:1455/auth/callback` **trên máy dev**.
Đồng ý quyền dùng ChatGPT plan. Nếu từ chối, chạy lại `login
--enable-plan-usage`. File `~/.hindsight/chatgpt/credentials.json` được ghi
mode 0600. Chuyển qua stdin từ máy dev, không lưu file trung gian trên host
server (script dùng container chạy một lần để cài credential):

```bash
ssh hieu@100.77.187.94 '~/hindsight/server-setup/bin/chatgpt-login.sh' < ~/.hindsight/chatgpt/credentials.json
ssh hieu@100.77.187.94 '~/hindsight/server-setup/bin/chatgpt-login.sh --status'
uvx --python 3.11 --from hindsight-api-slim==1.1.0 hindsight-admin chatgpt logout --local-only
```

**Chỉ dùng `logout --local-only` trên máy dev.** `logout` thường thu hồi
session trên server. Token refresh xoay vòng nên sau khi chuyển, chỉ server
được dùng bản credential này. Volume `chatgpt_credentials` phải ghi được;
`chatgpt-volume-init` cấp quyền UID 1000 của image. Chạy lại
`bin/bootstrap.sh` để xác nhận status và `/health`.

Đổi sang OpenAI API key: sửa **chỉ** `HINDSIGHT_API_LLM_PROVIDER=openai`
trong `base.env`, điền `HINDSIGHT_API_LLM_API_KEY` trong `secrets.env`, rồi
`bin/hs up -d`. Quay lại ChatGPT: đổi dòng đó thành `chatgpt`, chạy
`bin/hs up -d`; nếu volume mất, đăng nhập và chuyển lại như trên.

### 4.3 Bucket R2 + lifecycle rule + token scoped

1. Cloudflare dashboard → R2 → tạo bucket `hindsight-hieutk-dev-backups`
   (khớp `R2_BUCKET` trong `base.env`; đổi tên thì sửa cả hai).
2. Lifecycle rule trên bucket đó (không cần prefix `staging/` — `backup-r2.sh`
   dump ra file tạm trên đĩa local, validate xong mới upload thẳng vào
   `db/6h/`, không còn bước trung gian nào trên R2):
   - prefix `db/6h/` → expire sau ví dụ **7 ngày**.
   - prefix `db/daily/` → **30 ngày**, `db/weekly/` → **90 ngày**,
     `db/monthly/` → giữ lâu hơn hoặc vô thời hạn, theo nhu cầu.
3. Tạo R2 API token **scoped theo đúng bucket này**, quyền Object Read &
   Write — không cần quyền account-level.
4. Điền vào `secrets.env`: `RCLONE_CONFIG_R2_ENDPOINT`,
   `RCLONE_CONFIG_R2_ACCESS_KEY_ID`, `RCLONE_CONFIG_R2_SECRET_ACCESS_KEY`.

### 4.4 Cài rclone + systemd timer + cloudflared

```bash
bin/install-systemd.sh --dry-run   # xem trước, không đụng gì
bin/install-systemd.sh
```

Script này:

- cài rclone (static binary, `~/.local/bin/rclone`, không cần sudo);
- cài các unit trong `systemd/` vào `~/.config/systemd/user/`, enable +
  start 4 timer backup + 1 timer diễn tập restore;
- copy `cloudflared/config.yml` → `~/.cloudflared/hindsight-config.yml`
  (chỉ copy nếu chưa có — không đè file bạn đã sửa);
- kiểm tra `loginctl ... Linger` — bắt buộc để timer sống qua logout/reboot;
  tự `loginctl enable-linger` nếu chưa bật, báo lỗi rõ nếu cần `sudo` làm
  thay.

`cloudflared-hindsight.service` được **enable nhưng không start** — nó cần
tunnel UUID + file credentials chưa tồn tại. Tạo tunnel:

```bash
cloudflared tunnel login                 # một lần, mở browser xác thực
cloudflared tunnel create hindsight      # in ra UUID + ghi credentials JSON
```

Sửa `~/.cloudflared/hindsight-config.yml`: thay hai chỗ
`REPLACE_WITH_HINDSIGHT_TUNNEL_UUID` bằng UUID vừa tạo (đúng ở cả `tunnel:`
và đường dẫn `credentials-file:`). Rồi trên Cloudflare dashboard (Zero
Trust → Networks → Tunnels → hindsight → Public hostnames), hoặc bằng
`cloudflared tunnel route dns hindsight hindsight-api.hieutk.dev` +
`... hindsight.hieutk.dev`, trỏ hai hostname về tunnel này — ingress rule
bên trong `config.yml` sẽ định tuyến tiếp vào `127.0.0.1:8888`/`:9999`.

```bash
systemctl --user start cloudflared-hindsight
systemctl --user status cloudflared-hindsight
```

Đặt Cloudflare Access trước `hindsight.hieutk.dev` (Zero Trust → Access →
Applications → Self-hosted) — xem §2.

### 4.5 Kiểm tra

```bash
bin/hs ready
bin/smoke.sh
```

### 4.6 Chuyển từ model local sang OpenAI embeddings (một lần)

v1.1.0 **không tự re-embed** khi đổi 384 → 1536 chiều: startup từ chối DB còn
embedding cũ. `hindsight-admin export-bank` bỏ vectors và `import-bank` tạo
vectors mới, nhưng chỉ nhập vào bank chưa tồn tại. `bin/reembed.sh` xuất từng
bank, đổi tên DB cũ để giữ nguyên bản gốc, nhập vào DB mới, so sánh số bank và
memory unit, kiểm tra toàn bộ vector 1536 chiều, rồi mới bật app. Dừng ghi vào
Hindsight trong suốt quá trình; giữ đủ dung lượng cho DB cũ + DB mới + dump.

Trên server, tại `~/hindsight/server-setup`:

```bash
# 1. Tạo OpenAI project key, giới hạn quyền embeddings nếu có thể và đặt budget.
#    Điền HINDSIGHT_API_EMBEDDINGS_OPENAI_API_KEY vào secrets.env bằng editor.
git -C .. pull
bin/hs pull
bin/hs stop hindsight              # đóng khoảng ghi trước bản backup
bin/backup.sh pre-embeddings-manual # ghi lại đường dẫn dump in ra
bin/hs up -d db                     # chỉ DB: app chưa thể boot với vector cũ
bin/reembed.sh                      # dry-run, không thay đổi trạng thái
bin/reembed.sh --yes                # tự backup lần nữa trước khi đổi DB
bin/smoke.sh
bin/hs ready
# Đo thời gian vài lệnh recall đại diện; kiểm tra kết quả và log timeout.
```

`bin/reembed.sh` chờ app sẵn sàng tối đa 300 giây; đặt `HINDSIGHT_REEMBED_READY_TIMEOUT` để đổi thời hạn này (không đổi mặc định của `bin/hs ready`).

Không chạy `bin/hs up -d` toàn stack trước `reembed.sh`: DB cũ có vector 384
chiều và Hindsight sẽ từ chối model 1536 chiều. Script giữ DB cũ tên
`hindsight_db_pre_embeddings_<giờ>` và in đường dẫn dump. Chạy lại script sau
khi thành công là no-op. **Giữ dump pre-switch bên ngoài lịch prune 14 bản**
(sao chép ra nơi an toàn); volume `hindsight_hf_cache` cũ chỉ dọn về sau.
`smoke.sh` và `restore-db.sh --drill-full <dump mới>` tiếp tục chạy: container
diễn tập nhận cùng env từ Compose, gồm key embedding riêng.

Rollback (thực hiện trước khi mở lại ghi; dùng đúng đường dẫn dump đã ghi):

```bash
bin/hs stop hindsight
# Sửa version.env: HINDSIGHT_IMAGE_SUFFIX= (để trống = image full 1.1.0)
# Sửa base.env: HINDSIGHT_API_EMBEDDINGS_PROVIDER=local,
#               HINDSIGHT_API_RERANKER_PROVIDER=local
bin/hs pull
bin/restore-db.sh --yes --no-start <dump-pre-switch-db.sql.gz>
bin/hs up -d
bin/hs ready
bin/smoke.sh
```

Nếu OpenAI trả 401: kiểm tra project key đúng biến
`HINDSIGHT_API_EMBEDDINGS_OPENAI_API_KEY`, quyền embeddings và quota/billing;
không đổi `HINDSIGHT_API_LLM_API_KEY` (ChatGPT OAuth). Nếu log báo dimension
mismatch: dừng app, chạy `reembed.sh --yes` khi DB vẫn là bản cũ, hoặc restore
dump pre-switch và làm lại. Nếu import fail, script cố khôi phục tên DB cũ,
giữ archive và dump; xem log, kiểm tra DB trước khi thử lại.
---

## 5. Backup

```bash
bin/backup.sh                 # pg_dump local, giữ 14 bản (đổi bằng HINDSIGHT_BACKUP_KEEP)
ls backups/
```

Chỉ cần backup Postgres — attachment Hindsight lưu native trong Postgres
(`BYTEA`, xác nhận trong `hindsight_api/config.py`:
`DEFAULT_FILE_STORAGE_TYPE = "native"`), không có volume uploads riêng. Volume
Volume `hf_cache` cũ chỉ chứa model weight tải lại được, không backup và
không còn mount trong image slim.
Volume `chatgpt_credentials` **không backup lên R2** vì backup R2 hiện không
mã hóa. Mất server thì đăng nhập ChatGPT và chuyển credential lại (§4.2).

### Backup lên R2

Tự động qua systemd user timer (`Persistent=true` nên chạy bù lần bị lỡ khi
máy reboot — vòng lặp sleep trong container không có cơ chế này).

`bin/backup.sh`/`bin/backup-r2.sh` cầm khoá `flock` dùng chung với
restore/upgrade/check-upstream (`server-setup/.ops.lock`, chờ tối đa 1 giờ)
— xem §8b để biết chi tiết cơ chế và cách đọc lỗi "could not acquire
.ops.lock".

⚠️ **`OnCalendar=` trong các file `.timer` không có hậu tố timezone, nên
systemd hiểu nó theo giờ LOCAL của hệ thống** — có thể là UTC hoặc đã là
Asia/Saigon, tuỳ máy được cài thế nào. Kiểm tra trước khi tin bảng dưới:

```bash
timedatectl   # xem dòng "Time zone:"
```

Bảng dưới ghi theo hai giả định — đọc đúng dòng khớp với output `timedatectl`
của bạn:

| Timer | Nếu server = UTC (literal = UTC) | Nếu server = Asia/Saigon (literal = ICT) | Prefix |
|---|---|---|---|
| `@6h` | 00:15/06:15/12:15/18:15 UTC = 07:15/13:15/19:15/01:15 ICT | 00:15/06:15/12:15/18:15 ICT trực tiếp | `db/6h/` — dump thật |
| `@daily` | 01:05 UTC = 08:05 ICT | 01:05 ICT trực tiếp | `db/daily/` — promote server-side |
| `@weekly` | CN 01:20 UTC = CN 08:20 ICT | CN 01:20 ICT trực tiếp | `db/weekly/` |
| `@monthly` | mùng 1, 01:35 UTC = mùng 1, 08:35 ICT | mùng 1, 01:35 ICT trực tiếp | `db/monthly/` |
| `hindsight-upgrade-check` | CN 02:00 UTC = CN 09:00 ICT | CN 02:00 ICT trực tiếp | không phải backup — kiểm bản mới (§8b) |

Muốn một giờ ICT cụ thể (ví dụ chạy `@daily` đúng 01:05 sáng giờ Việt Nam)
mà server lại đang set UTC: sửa `OnCalendar=` trong file `.timer` tương ứng
trừ đi 7 giờ (01:05 ICT = 18:05 UTC hôm trước), rồi `bin/install-systemd.sh`
lại để cài file đã sửa. `systemd-analyze calendar --iterations=5
'<OnCalendar của bạn>'` in ra lần chạy kế tiếp theo giờ LOCAL hệ thống —
dùng nó để xác nhận trước khi tin bất kỳ con số nào ở đây.

(Lệch 5-15 phút so với timer cùng tên của Multica/Omnigent, tính theo cùng
giờ local của server — xem §9 nếu cả ba có vẻ chạy cùng lúc mà bạn không
ngờ tới.)

```bash
systemctl --user list-timers 'hindsight-backup@*'
journalctl --user -u 'hindsight-backup@6h' -n 30
systemctl --user start hindsight-backup@6h     # chạy ngay
bin/backup-r2.sh 6h                            # chạy tay, xem output trực tiếp
```

**Script không bao giờ xoá.** Hết hạn do R2 lifecycle rule lo (§4.3), nên
server bị chiếm cũng không xoá được lịch sử.

**Dump hợp lệ được xác định bằng cấu trúc, không phải kích thước.**
`bin/backup.sh` và `bin/backup-r2.sh` đều kiểm `gzip -t` + có đúng dòng
chân trang `-- PostgreSQL database dump complete` của `pg_dump`
(`bin/lib/dump.sh`) — **không** còn ngưỡng byte tối thiểu. Một DB mới khởi
tạo, chưa chạy migration nào, dump ra chỉ ~400 byte (đã đo thật) nhưng vẫn
là dump hợp lệ; ngưỡng byte cũ (2048) từng làm chính bước backup an toàn
trước khi restore (§6) fail trên đúng server mới cài.

⚠️ **`RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true` là bắt buộc.** Token R2 scoped
theo bucket không có quyền `CreateBucket`, mà rclone mặc định gọi nó để
kiểm tra bucket tồn tại trước khi upload → mọi lần ghi fail với
`CreateBucket 403 AccessDenied`. Lỗi này trông hệt như credential sai.

**Dump tạm không còn nằm trên `/tmp`.** `bin/backup-r2.sh` (chế độ `6h`) và
`bin/restore-db.sh` ghi file dump nén đầy đủ qua `dump_tmp_dir()`
(`bin/lib/dump.sh`): ưu tiên `TMPDIR` nếu bạn/một đơn vị systemd tự set nó,
rồi đến `HINDSIGHT_BACKUP_TMPDIR`, mặc định `backups/tmp` — cùng ổ đĩa với
`backups/` (còn ~28GB trống), **không phải** `/tmp` (tmpfs RAM, quota theo
user chỉ 2-2.8GB tuỳ lần boot — nguyên nhân outage backup R2 từ
2026-12-20 đến 2026-12-28: dump nén ~2.64GB vượt quota). **Chỉ mặc định
`backups/tmp` mới tự `mkdir -p`** — nếu bạn set tay `TMPDIR` hoặc
`HINDSIGHT_BACKUP_TMPDIR` thì thư mục đó phải đã tồn tại và ghi được sẵn,
script **không bao giờ** tự tạo nó (set nhầm đường dẫn/sai filesystem thì
báo lỗi rõ ngay thay vì âm thầm tạo ra một thư mục không ai định dùng).
File dump tạm luôn mode `0600`. Mỗi lần chạy quét và xoá file tạm còn sót
lại từ lần chạy trước bị `SIGKILL` (tín hiệu duy nhất không trap được —
`SIGTERM`/`SIGINT`/`SIGHUP`, kể cả qua `timeout` ở `upgrade.sh` hay
`TimeoutStartSec` của systemd, đều dọn dẹp và thoát khác 0 ngay) — tiền tố
file tạm giờ **gắn riêng theo từng checkout** (sha256 của đường dẫn
`CONFIG_DIR` — dùng sha256 chứ không phải `cksum` 32-bit vì `cksum` **va
chạm thật** giữa hai đường dẫn checkout khác nhau, đã xác nhận cụ thể),
nên nếu hai checkout trỏ chung một thư mục tạm (ví dụ cùng
`TMPDIR=/var/tmp`) thì mỗi bên chỉ bao giờ quét/xoá đúng file của chính
mình, không đụng tới file checkout kia đang dùng dở. Việc quét cũng chỉ
khớp đúng hình dạng tên file thật sự tạo ra (tiền tố + 6 ký tự ngẫu nhiên
+ `.sql.gz`) nên một file cùng tiền tố nhưng khác hình dạng (ví dụ
`<tiền-tố>.notes`) không bao giờ bị đụng tới; bỏ qua symlink và thư mục
trùng tên (không theo, không xoá); và không bao giờ làm hỏng lần chạy
chỉ vì gặp một file phải bỏ qua — chỉ xoá file thật (`-f`) mà chính user
này sở hữu, **không bao giờ** đụng tới `backups/` hay file của
process/checkout khác. Lưu ý: việc quét này chỉ dọn file dump tạm — một
lần chạy `restore-db.sh --drill` bị `SIGKILL` vẫn có thể để lại database
`restoretest_*` hoặc container `drill-full` chưa dọn; đây là khoảng trống
có sẵn từ trước, thay đổi này không khắc phục.

⚠️ Nếu server đang có drop-in tạm thời đặt `TMPDIR=/var/tmp` riêng cho
`hindsight-backup@.service` (file
`~/.config/systemd/user/hindsight-backup@.service.d/tmpdir.conf`) — sau
khi deploy bản có `dump_tmp_dir()` ở trên thì không còn cần nữa (mặc định
mới đã tự dùng `backups/tmp` trên ổ đĩa mà không cần `TMPDIR`). Xoá nó đi
cho gọn (không bắt buộc — `TMPDIR` set tay luôn được tôn trọng, không xung
đột với mặc định mới):

```bash
rm ~/.config/systemd/user/hindsight-backup@.service.d/tmpdir.conf
systemctl --user daemon-reload
```

**`daily`/`weekly`/`monthly` kiểm tuổi bản `6h` mới nhất trước khi coi là
xong.** Luôn copy bản `6h` mới nhất sang tầng đích TRƯỚC (không bao giờ để
mất bản tốt cuối cùng chỉ vì tầng `6h` tự nó đang hỏng — bản `6h` hết hạn
sau 7 ngày theo lifecycle rule, §4.3), nhưng nếu bản đó cũ hơn
`HINDSIGHT_BACKUP_STALE_HOURS` (mặc định **18 giờ** — chịu được đúng một
lần `6h` bị lỡ, ~12 giờ, nhưng không chịu được outage cỡ một ngày; so sánh
tính theo **giây**, không làm tròn xuống giờ, nên ví dụ 18h30m luôn bị
coi là quá hạn với ngưỡng 18h) thì script thoát khác 0, in rõ tên
bản/tuổi (dạng `XhYm old`)/ngưỡng, để `OnFailure`
(`systemd/hindsight-backup@.service`) gửi Telegram. Biến này chỉ được đọc
khi thật sự cần promote (`daily`/`weekly`/`monthly`) — set sai hay để
rỗng không ảnh hưởng gì tới `6h`; nếu set thì phải là số nguyên dương
**từ 1 đến 8760 giờ (1 năm)** — quá 8760 cũng bị coi là invalid, không
được để rỗng, số có số 0 ở đầu như `08` vẫn hợp lệ (miễn giá trị thật sự
trong khoảng 1-8760). Trần 8760 không chỉ là giới hạn nghiệp vụ hợp lý mà
còn chặn một lớp lỗi khác: hai giá trị có thật từng lọt qua kiểm tra cũ —
`2562047788015216` (làm một bản mới toanh bị coi là "cũ", do tràn số khi
nhân 3600) và `18446744073709551617` (được chấp nhận thẳng, do tràn số
tương tự) — giờ bị loại ngay từ bước đếm số chữ số, trước khi có phép
tính nào chạy. Một bản
`6h` có stamp **trong tương lai** (lệch giờ hệ thống) được chấp nhận là
"mới" trong khoảng 5 phút sai lệch cho phép; lệch xa hơn thì script từ
chối luôn (không bao giờ âm thầm coi là mới chỉ vì tuổi tính ra âm). Đây
đúng là cách phát hiện sự cố 2026-12-20→28: tầng `6h` lỗi liên tục 9 ngày
nhưng `daily` (rồi `weekly` ngày 27/12) vẫn "thành công" vì chỉ re-copy
đúng bản 20/12 mỗi lần — không có cơ chế này thì không ai biết tầng `6h`
đã chết.
---

## 6. Restore (thật)

`bin/restore-db.sh` là **nguồn sự thật duy nhất** cho restore — cả restore
thật và diễn tập đều đi qua nó.

⚠️ **`db` cần `shm_size: 256m` trong `compose.yaml` (đã có từ bản này) —
container PHẢI được tạo lại một lần để áp dụng.** Mặc định Docker (64MiB)
không đủ: thử thật trên server (2026-11-11), `--drill` một bản dump
~1.3GB bị lỗi `could not resize shared memory segment ... No space left
on device` (`docker logs hindsight-db-1`) — import thử (bước 6 dưới) và
restore thật đi qua CÙNG container `db`, cùng giới hạn, nên restore thật
hỏng y vậy. `dynamic_shared_memory_type=posix` dùng `/dev/shm` cho DSM
segment của parallel worker; `max_parallel_maintenance_workers=2` nghĩa
là một `CREATE INDEX` lớn khi restore có thể cần ~2×64MB cùng lúc — đã
vượt hẳn mặc định 64MiB. `/dev/shm` là tmpfs, 256m chỉ tốn RAM thật lúc
nó được dùng (restore/maintenance), không tốn gì khi rảnh — an toàn trên
RAM hạn chế của server này (xem `docs/RUNBOOK.md` §0).

### Lock-table capacity (`max_locks_per_transaction`)

⚠️ **`db` cần `max_locks_per_transaction=1024` trong `compose.yaml` (đã có
từ bản này, qua `command:` của service `db`) — container PHẢI được tạo lại
một lần để áp dụng, GUC này chỉ đọc được lúc Postgres khởi động.** Restore
chạy `psql -1` (một transaction duy nhất — xem bước 12 dưới): mỗi
`CREATE TABLE`/`INDEX`/`SEQUENCE` và mỗi `ADD CONSTRAINT` trong dump giữ
một khoá tới hết transaction đó, không nhả ra cho tới khi commit. Đo thật
trên scratch Postgres cùng major version (pgvector/pgvector:pg18, 2026-12),
một transaction duy nhất, KHÔNG có gì khác chạy đồng thời, mỗi ranh giới
pass/fail xác nhận lại ít nhất hai lần để loại nhiễu ±1 từ hoạt động nền
(autovacuum...):
mặc định `max_locks_per_transaction=64` (tức `64 × (100 + 0) = 6400` khoá
danh nghĩa) — tạo đúng **7356 object rẻ (bảng rỗng) thì qua, 7357 thì lỗi
đúng** `ERROR: out of shared memory` / `HINT: ... max_locks_per_transaction`;
với partial HNSW index THẬT trên một bảng (không phải bảng rỗng), ngưỡng
này cao hơn hẳn — đúng **14708 thì qua, 14709 thì lỗi** (hai loại object
này KHÔNG tốn khoá như nhau; phần chênh lệch gần gấp đôi này chưa được
xác minh nguyên nhân nên không khẳng định ở đây). Cả hai số đều CAO hơn
công thức danh nghĩa 6400, nhờ hash table của Postgres tự giãn ra ngoài
kích thước danh nghĩa. Ở `max_locks_per_transaction=1024`, object rẻ:
đúng **109382 thì qua, 109383 thì lỗi**.

**Lỗi này KHÔNG chỉ xảy ra lúc restore**: ứng dụng thật cũng có thể dính,
vì planner khoá `AccessShareLock` lên MỌI index của một bảng khi lập kế
hoạch truy vấn, không chỉ index được chọn — một session thật chạm
`memory_units` (bảng có ~2900 index) ĐÃ từng được quan sát tự giữ ~2900
khoá chỉ bằng MỘT câu query. Vì vậy, số object riêng của dump KHÔNG đủ để
quyết định có lỗi hay không: dump thật của sự cố 2026-12-29 (33 bảng + 2
sequence + 2969 index không-phải-constraint + 61 constraint = 3065 object
đếm được) đáng lẽ qua được công thức cũ (nửa 6400 = 3200 > 3065), nhưng
restore thật ở ĐÚNG cấu hình 64 đó vẫn lỗi. **Số session đồng thời thật
sự đang chạm `memory_units` tại đúng thời điểm sự cố KHÔNG được ghi lại**
— tái hiện bên dưới cho thấy nguyên nhân do concurrency là khả năng cao
nhất khớp với triệu chứng quan sát được, không phải một cơ chế đã xác
lập chắc chắn. `check_lock_capacity` trong `restore-db.sh` (bước 5 dưới)
cộng thêm số index của bảng-bận-nhất trong dump vào tổng cần so sánh,
coi như có ÍT NHẤT một session đồng thời đang query đúng bảng đó khi
restore chạy — đây là **một heuristic thận trọng được CHỌN để chặn đúng
cấu hình đã biết là lỗi** (xem tái hiện bên dưới cần K=10, không phải
K=1, để mô phỏng đúng cấu hình đó), không phải khẳng định rằng một
session đồng thời luôn luôn "đủ" trong mọi trường hợp, hay là cơ chế đã
được xác lập của sự cố 2026-12-29. Mô hình tĩnh này được chọn thay vì lấy
mẫu `pg_locks` tại một thời điểm, vì một lần lấy mẫu không chứng minh
được gì cho thời điểm KẾ TIẾP.

**Tái hiện bằng container scratch (2026-12-30, pgvector/pgvector:pg18,
`max_connections=100`)**: dựng bảng "bận nhất" với 2900 partial HNSW
index thật; mở K session đồng thời, mỗi session `BEGIN; SELECT ... FROM`
bảng đó rồi giữ transaction mở (mỗi session tự giữ ~2911 khoá, khớp số
quan sát thật); đồng thời chạy MỘT transaction tạo 3000 partial HNSW
index thật trên một bảng khác (mô phỏng restore). Ở `max_locks_per_transaction=64`:
**K=9 vẫn qua, K=10 lỗi đúng** `ERROR: out of shared memory` /
`HINT: ... max_locks_per_transaction` (tái hiện được hai lần liên tiếp) —
cần MƯỜI session đồng thời, không phải một, để tái hiện đúng cấu hình đã
biết là lỗi; đây là bằng chứng mạnh nhất hiện có cho khả năng "concurrency
là nguyên nhân", không phải xác nhận con số session thật tại thời điểm sự
cố. Cùng kịch bản đó ở `max_locks_per_transaction=1024`: thử tới K=95 (gần
hết `max_connections=100` của chính container, không thể mở nhiều
session đồng thời hơn để thử tiếp) — KHÔNG lỗi; ngưỡng lỗi thật của 1024
trong kịch bản này VẪN CHƯA biết, chỉ biết nó cao hơn mức có thể thử ở
đây. Nói cách khác: 1024 cho dư địa rất lớn so với 64 trong kịch bản tái
hiện ĐÚNG LỖI đã quan sát ở sự cố thật (nguyên nhân thật của sự cố CHƯA
được chứng minh — xem đoạn trên), nhưng "rất lớn" ở đây là so với giới
hạn thử nghiệm, không phải một con số đã đo được.

Chi phí: ~54.4MB shared memory cố định lúc Postgres khởi động (đo bằng
`pg_shmem_allocations`), không tính theo số connection hay số bank. **Đây
là dư địa (headroom), không phải fix vĩnh viễn**: `check_lock_capacity`
budget nửa công thức danh nghĩa 1024 × 100 = 102.400 (tức ~51.200) cho
tổng [object của dump + index của bảng-bận-nhất] — hôm nay tổng đó
≈ 3065 + 2902 = 5967, nên công thức này bắt đầu TỪ CHỐI (không phải "lỗi
thật sẽ xảy ra") ở mức ≈ 51200/5967 ≈ **8-9 lần** số bank hiện tại (961
bank → khoảng 8500 bank thì CHECK NÀY bắt đầu từ chối lại — một mốc tính
từ công thức, không phải điểm đã đo hay dự đoán lỗi thật sẽ xảy ra ở đó),
THẤP HƠN con số 16-17 lần ước tính trước đây — vì mô hình cũ chỉ tính
riêng dump, chưa cộng phần "ít nhất một session đồng thời" ở trên. Không
phải vô hạn: số index tăng theo số bank. Revisit setting này (và margin
trong `check_lock_capacity`) trước khi bank tiệm cận mốc đó, hoặc sớm hơn
nếu số index/bank thay đổi.

**Kiểm tra dung lượng/mức dùng hiện tại** (không cần dừng gì):
```bash
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/hs exec -T db psql -U hindsight_user -d postgres -tAc "show max_locks_per_transaction" -tAc "show max_connections" -tAc "show max_prepared_transactions"'
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/hs exec -T db psql -U hindsight_user -d postgres -tAc "select count(*) from pg_locks"'   # mức dùng tức thời
```

Áp dụng một lần (bắt buộc trước khi tin kết quả `--drill` hay restore thật
trên server đang chạy — compose đổi `shm_size`/`max_locks_per_transaction`
không tự áp dụng cho container đã tồn tại, `restart` KHÔNG đủ, phải
recreate):

⚠️ **`bin/hs up -d db` DỪNG rồi tạo lại container `db` — gây gián đoạn
ngắn thật sự**, không chỉ là một lệnh vô hại: container `hindsight` (và
`chatgpt-volume-init`) KHÔNG bị đụng tới, volume `pgdata` KHÔNG mất gì,
nhưng mọi kết nối Postgres đang mở từ `hindsight` tới `db` bị cắt ngay khi
container cũ dừng — request retain/recall đang chạy (từ hook Claude
Code/Codex, hoặc `seed-repo-bank.sh`) có thể fail trong vài giây, tới khi
`hindsight` tự reconnect và container `db` mới qua được healthcheck
(`pg_isready`, tối đa 10×10s = 100s theo cấu hình trong `compose.yaml`).
Chọn lúc ít người/agent đang dùng Hindsight, và kiểm tra trước không có
backup/restore/upgrade nào đang chạy (cùng khoá `flock` ở §8b):

```bash
ssh hieu@100.77.187.94 'lslocks --output PID,COMMAND,PATH | grep -F .ops.lock || true'
# có output (PID) -> đợi xong hoặc hỏi người đang chạy, đừng recreate giữa chừng
```

```bash
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/hs up -d db'
# xác nhận shm_size đã áp dụng:
ssh hieu@100.77.187.94 'docker inspect --format "{{.HostConfig.ShmSize}}" hindsight-db-1'   # phải ra 268435456
# xác nhận max_locks_per_transaction đã áp dụng:
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/hs exec -T db psql -U hindsight_user -d postgres -tAc "show max_locks_per_transaction"'   # phải ra 1024
```

Sau đó xác nhận cả `db` lẫn `hindsight` đều khoẻ lại trước khi coi là xong
(không chỉ tin container đã "Up"):

```bash
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/hs ps && bin/hs ready'
```

Rồi chạy lại diễn tập để xác nhận đã hết lỗi shm (xem §7):

```bash
ssh hieu@100.77.187.94 'cd ~/hindsight/server-setup && bin/restore-db.sh --drill backups/20261109-030157-pre-per-repo-pilot-20261109-db.sql.gz'
```

```bash
bin/restore-db.sh r2:latest              # bản 6h mới nhất trên R2
bin/restore-db.sh r2:latest:weekly       # bản weekly mới nhất
bin/restore-db.sh r2:db/daily/20260901T010500Z.sql.gz   # key chính xác
bin/restore-db.sh backups/20260901-120000-manual-db.sql.gz   # file local
```

Thứ tự thực hiện (fail-closed — mọi bước fetch/verify/**kiểm bảng
khoá**/**import thử** chạy TRƯỚC khi đụng gì tới DB thật hay dừng app;
destructive thật sự chỉ bắt đầu từ bước 9):

1. Tải bản dump (hoặc copy file local) vào file tạm.
2. Verify: không rỗng, `gunzip -t` qua được.
3. **Validate cấu trúc** (`bin/lib/dump.sh`): phải có đúng header
   `\restrict <key>` + banner `-- PostgreSQL database dump` + ít nhất một
   dòng `SET `, và trailer khớp key `\unrestrict <key>` — không chỉ
   `gunzip -t` (file gzip hợp lệ nhưng toàn rác KHÔNG phải SQL vẫn qua được
   `gunzip -t`).
4. **Đảm bảo `db` đang chạy (KHÔNG động vào `hindsight`)** — kiểm bằng
   `hs exec -T db true` (rẻ, không khởi động gì): nếu `db` đã chạy, bỏ qua
   luôn bước tiếp theo. Chỉ khi `db` KHÔNG chạy — restore "lạnh" thật sự:
   server mới, chưa chạy gì, hoặc đang hồi phục sau sự cố — restore thật
   mới chạy `bin/hs up -d db` để tạo/khởi động nó. **`--drill` KHÔNG BAO
   GIỜ tự chạy `up -d db`**: nếu `db` không chạy, `--drill` từ chối ngay
   với thông báo rõ ràng thay vì tự khởi động (hay tệ hơn, tự tạo lại)
   nó — `docker compose up` sẽ TẠO LẠI một container đang chạy nếu cấu
   hình thực tế của nó khác `compose.yaml` hiện tại (đúng tình huống ngay
   sau khi kéo bản vá này về nhưng CHƯA áp dụng bước một-lần ở trên), nên
   gọi nó vô điều kiện sẽ khiến một lần `--drill` định kỳ/thủ công gây
   gián đoạn thật cho `hindsight` — trái hẳn cam kết "không đụng DB/app
   thật" của `--drill`.
5. **Kiểm dung lượng bảng khoá (`check_lock_capacity`)** — đếm số
   `CREATE TABLE`/`INDEX`/`SEQUENCE`/`ADD CONSTRAINT` trong dump, đọc
   `max_locks_per_transaction`/`max_connections`/`max_prepared_transactions`
   đang cấu hình trên `db`, rồi từ chối NGAY, trước khi import bất cứ gì,
   nếu dump rõ ràng quá to so với CẤU HÌNH HIỆN TẠI (dùng nửa công thức
   danh nghĩa, nửa còn lại dành cho app thật đang chạy song song — xem §6
   phần "Lock-table capacity" và comment trong `check_lock_capacity`). Một
   dump không tạo object nào mới (ví dụ cài mới hoàn toàn, chưa có schema)
   bỏ qua bước này, không cần đọc cấu hình. Nếu bước này từ chối: xem §9
   hàng "`check_lock_capacity`"/"`max_locks_per_transaction`".
6. **Import thử vào DB tạm `restoretest_<ts>_<pid>`** — đúng logic
   `--drill` (xem §7): import toàn bộ dump, kiểm 4 bảng cốt lõi. SQL hợp lệ
   về cú pháp gzip nhưng sai (hoặc dump thiếu bảng cốt lõi) bị bắt NGAY ĐÂY,
   trước khi DB thật hay `hindsight` bị động tới. Cần đĩa trống ≈ bằng
   kích thước DB thật (import thêm một bản sao đầy đủ, tạm thời) — kiểm
   trước khi restore dump lớn:
   ```bash
   bin/hs exec -T db psql -U hindsight_user -d hindsight_db \
     -tAc "SELECT pg_size_pretty(pg_database_size('hindsight_db'));"
   df -h /var/lib/docker   # hoặc nơi Docker lưu volume trên server bạn
   ```
7. Xoá DB tạm (`dropdb`). **Xoá fail cũng dừng script** (không chỉ cảnh
   báo) — DB thật và `hindsight` vẫn chưa bị đụng, nhưng dropdb fail là
   dấu hiệu bất thường ở container `db` đáng dừng lại kiểm tra, không nên
   âm thầm tiếp tục.
8. Hỏi xác nhận (bỏ qua bằng `--yes`) — chỉ tới đây mới hỏi, sau khi đã
   biết chắc dump import được.
9. `bin/hs stop hindsight`, xác nhận đã dừng thật (không chỉ tin lệnh
   stop) — làm TRƯỚC bước backup, không phải sau: backup trước rồi mới
   dừng để lại khoảng hở, ghi dữ liệu giữa hai mốc đó vừa không có trong
   bản pre-restore vừa mất luôn khi `DROP DATABASE` ở bước 11.
10. **Backup pre-restore local** — bắt buộc phải thành công, nếu không
    script dừng tại đây (hindsight đã dừng nhưng DB thật chưa bị đụng gì).
11. `DROP DATABASE ... WITH (FORCE); CREATE DATABASE ...`
12. Restore (`psql -1 -f -` — một transaction, lỗi giữa đường thì rollback
    toàn bộ, không để DB ở trạng thái nửa vời — dù ở điểm này gần như không
    thể fail nữa, vì bước 6 đã chứng minh đúng bản dump này import sạch).
13. `bin/hs up -d hindsight` + `bin/hs ready` — dùng `up -d`, không phải
    `start`, vì `start` chỉ khởi động được container ĐÃ TỒN TẠI; sau `hs down`
    hoặc trên server chưa từng chạy, container đó chưa được tạo, `start` sẽ
    im lặng không làm gì và `hs ready` sẽ timeout vào chỗ không có gì đang
    chạy. Bỏ qua bước này bằng `--no-start`, dùng trong rollback của
    `upgrade.sh` — image cũ tự lên lại ở bước sau.

Nếu bước 12 fail: hindsight **không** được start lại, script in sẵn lệnh
restore lại từ bản pre-restore vừa tạo ở bước 10.
---

## 7. Diễn tập restore

### Thế nào là diễn tập

```bash
bin/restore-db.sh --drill r2:latest
```

Restore vào DB tạm `restoretest_<timestamp>_<pid>` (tên duy nhất mỗi lần
chạy — không thể trùng và xoá nhầm DB có sẵn), kiểm tra 4 bảng cốt lõi
(`banks`, `memory_units`, `entities`, `documents`) **tồn tại** (bắt buộc,
không điều kiện — bắt lỗi schema/dump hỏng).

Số dòng tối thiểu **chỉ áp dụng cho một bảng duy nhất: `banks`**, qua
`HINDSIGHT_DRILL_MIN_ROWS` (mặc định `1`) — không có knob nào khác, không
bảng nào khác bị so với nó:

- `banks` phải ≥ `HINDSIGHT_DRILL_MIN_ROWS` — phép kiểm "có phải backup của
  instance đã dùng thật không"; set `HINDSIGHT_DRILL_MIN_ROWS=0` nếu server
  mới cài chưa từng tạo bank nào.
- `memory_units`, `entities`, `documents` **chỉ cần tồn tại, không bắt số
  dòng tối thiểu** — cả ba đều hợp lệ khi bằng 0: một bank có thể chưa
  retain gì (`PUT /v1/default/banks/{id}` tạo bank ngay, memory bằng 0,
  bình thường, không phải lỗi); entity là sản phẩm của một bước trích xuất
  riêng trên nội dung đã retain (`models.py: Entity.bank_id`, bảng nối
  `unit_entities`) — nội dung không sinh ra entity nào là bình thường;
  `memory_units.document_id` cũng không có ràng buộc NOT NULL buộc mọi
  memory phải thuộc một document.

Sau đó **luôn xoá** `restoretest_*` dù thành công hay thất bại. **Không bao
giờ đụng tới DB thật hoặc dừng `hindsight`.**

```bash
bin/restore-db.sh --drill --drill-full r2:latest
```

Thêm một bước: dựng tạm 1 container `hindsight` trỏ vào DB tạm, trên port
rảnh `127.0.0.1:18888` (đổi bằng `HINDSIGHT_DRILL_PORT`), chờ `/health`, so
`total` của `GET /v1/default/banks` giữa container tạm và instance đang
sống. Container tạm luôn bị xoá ở cuối (`docker rm -f`), dù kết quả gì.

### Lịch tự động

`bin/restore-db.sh` (cả restore thật và `--drill`) cầm khoá `flock` dùng
chung với backup/upgrade/check-upstream (`server-setup/.ops.lock` — xem
§8b).

Timer `hindsight-restore-drill.timer` chạy `--drill r2:latest` (không có
`--drill-full`, vì nó cần mở thêm port và tốn thêm vài chục giây — không
cần chạy tự động hằng tháng), `OnCalendar=*-*-14 20:30:00` (`RandomizedDelaySec=900`).
**Đây là giờ LOCAL của server, cùng cảnh báo TZ ở §5** — kiểm tra
`timedatectl` trước khi tin giờ thật:

| Nếu server = UTC | Nếu server = Asia/Saigon |
|---|---|
| 20:30 ngày 14 UTC = **03:30 ICT ngày 15** | **20:30 ICT ngày 14** trực tiếp |

Muốn cố định một giờ ICT cụ thể bất kể server set TZ gì: sửa `OnCalendar=`
trong `systemd/hindsight-restore-drill.timer` rồi chạy lại
`bin/install-systemd.sh`, theo cách tính ở §5.

```bash
systemctl --user list-timers hindsight-restore-drill.timer
journalctl --user -u hindsight-restore-drill -n 50
systemctl --user start hindsight-restore-drill   # chạy ngay, không đợi lịch
```

### Đọc kết quả thế nào

- **Thành công:** journal in số dòng từng bảng + dòng cuối
  `Drill OK — restoretest_... dropped.` exit code 0.
- **Thất bại ở bước tải/verify dump:** dump trên R2 đang hỏng/rỗng — kiểm
  tra `bin/backup-r2.sh` có chạy đúng giờ không (§5), xem có phải
  `RCLONE_CONFIG_R2_NO_CHECK_BUCKET` thiếu không.
- **Thất bại "table ... missing":** schema trong dump không khớp — dump từ
  version cũ hơn trước một migration lớn, hoặc dump bị cắt giữa đường.
- **Thất bại "'banks' has N row(s) (< HINDSIGHT_DRILL_MIN_ROWS)":** dump
  trông như của một instance chưa ai dùng — có thể đúng (server mới, chưa
  tạo bank nào — set `HINDSIGHT_DRILL_MIN_ROWS=0` để qua bước này) hoặc sai
  (backup-r2.sh đang dump nhầm DB/schema). Đây là bảng DUY NHẤT bị so số
  dòng — `memory_units`/`entities`/`documents` chỉ cần tồn tại, một bank
  chưa retain gì (0 memory) không bao giờ làm fail bước này.
- **`--drill-full` báo "bank count mismatch":** có thể chỉ vì có bank mới
  tạo SAU thời điểm dump — chạy lại với `r2:latest` (bản mới nhất) để xác
  nhận; nếu vẫn lệch, nghi ngờ dump bị thiếu dữ liệu.
- Chạy tay bất cứ lúc nào để xác minh ngay sau một thay đổi lớn (migration,
  nâng version) thay vì đợi lịch hằng tháng.
---

## 8. Upgrade + Rollback

```bash
bin/upgrade.sh 1.2.0
```

Thứ tự: **kiểm dung lượng bảng khoá của DB ĐANG CHẠY** (catalog thật, chưa
có dump nào — xem §6 "Lock-table capacity"; từ chối ngay ở đây, TRƯỚC khi
pull/dừng/backup bất cứ gì, nếu catalog hiện tại đã vượt ngưỡng) → in diff
commit giữa hai tag trên GitHub (`gh api ... compare`, bỏ qua nếu không có
`gh`) → hỏi xác nhận → **pull image đích** (CHƯA đổi gì trên đĩa — pull lỗi
thì không có gì phải rollback) → **dừng `hindsight`**
(giữ `db` sống) → **backup local** (bắt buộc — đây là bản dump duy nhất
dùng để rollback) → best-effort snapshot R2 `6h` của đúng bản đó → bump
`version.env` → `up -d` → chờ `/health` tối đa 5 phút.

**Vì sao dừng app TRƯỚC khi backup, không phải sau:** backup lấy *trước*
khi dừng app để lại một khoảng hở — mọi ghi dữ liệu xảy ra giữa lúc backup
xong và lúc app thực sự dừng sẽ mất nếu sau này phải rollback về bản đó.
Dừng app rồi mới backup đảm bảo bản dump là đúng-y trạng thái cuối cùng của
version cũ, không thiếu không dư.

Trap bắt lỗi được gắn **ngay trước** lệnh dừng `hindsight` — không phải sau
backup — nên mọi lỗi từ đó trở đi (dừng app fail, backup fail, hay bất cứ
gì sau đó) đều được xử lý, không exit im lặng bỏ app ở trạng thái dừng mà
không nói gì:

- **Nếu lỗi xảy ra TRƯỚC khi `version.env` bị đổi** (dừng app fail, backup
  fail, …): `version.env` vẫn còn version cũ, nên script tự chạy
  `hs up -d` để khởi động lại `hindsight` trên version cũ — không có gì
  trong DB cần rollback vì chưa đụng gì tới DB.
- **Nếu lỗi xảy ra SAU khi `version.env` đã đổi** (lên `up -d`/chờ
  `/health` fail): in lệnh rollback đúng thứ tự, nêu rõ tên file dump vừa
  tạo:

```bash
bin/hs stop hindsight
sed -i 's|^HINDSIGHT_VERSION=.*|HINDSIGHT_VERSION=<cũ>|' version.env
bin/restore-db.sh --yes --no-start <bản dump pre-upgrade>
bin/hs up -d
bin/hs ready
```

**Nếu bước `restore-db.sh` ở trên từ chối với lỗi dung lượng bảng khoá
(`max_locks_per_transaction`):** `hindsight` đã dừng sẵn rồi, nên thêm
`--lock-capacity-warn-only` ngay sau `--yes --no-start` để tiếp tục bất
chấp con số ước tính đó (import thử bắt buộc + restore trong một
transaction duy nhất vẫn bảo vệ dữ liệu như thường, không phụ thuộc flag
này) — chính `upgrade.sh` đã kiểm cùng một DB này ở bước đầu tiên của nó,
TRƯỚC khi đụng gì, nên con số ước tính không phải thông tin mới tại đây.

**Vì sao phải restore DB khi rollback:** Hindsight chạy migration khi
khởi động (`HINDSIGHT_API_RUN_MIGRATIONS_ON_STARTUP`, mặc định bật, migration
tự nhận là idempotent) — migration là **forward-only**. Khởi động lại image
cũ trên một DB mà image mới đã migrate là đi ngược, không phải là rollback.
`restore-db.sh` ở bước 3 phục hồi đúng bản dump lấy từ *trước* khi migration
mới chạy — và vì app đã dừng khi lấy bản đó (xem trên), phục hồi nó không
làm mất ghi dữ liệu nào.

Sau khi upgrade xong (dù rollback hay thành công): commit + push
`version.env` — script tự in sẵn lệnh đúng, dùng `git -C <repo-root>` nên
chạy được dù bạn đang ở cwd nào, không chỉ từ `~/hindsight/server-setup` —
rồi chạy `bin/smoke.sh`.

### 8b. Kiểm tra bản mới hằng tuần (tự động)

```bash
bin/check-upstream.sh             # chạy tay, giống hệt lịch tự động
bin/check-upstream.sh --dry-run   # chỉ đọc (release info, GHCR tag) — không upgrade/gửi tin/push
```

**Điều kiện trước:** cài `ops-notify` từ `Setup-Omnigent/docs/RUNBOOK.md §8`
(PR `tkhieu/Setup-Omnigent#38`) trên server. CLI nằm ở
`~/.local/bin/ops-notify`; template `ops-notify@.service` cũng được cài ở đó. Kiểm bằng `~/.local/bin/ops-notify --test` và xác nhận Telegram nhận tin. Không lưu token Telegram trong repo này.

**Tự động vs thủ công:**

- **PATCH** (cùng MAJOR.MINOR): chạy `bin/upgrade.sh --yes --auto-rollback --smoke <ver>`; nếu thành công, commit + push `version.env`, rồi gửi
  Telegram mức `info`. Các kết quả lỗi có tiêu đề và mức riêng ở bảng dưới.
- **MINOR/MAJOR**: không tự áp dụng. Gửi `info` kèm URL release và lệnh
  `bin/upgrade.sh <ver>` để nâng tay.
- Prerelease/draft/version cũ: bỏ qua. Lỗi tra GitHub release hoặc GHCR:
  ghi journal, exit khác 0, không gửi thông báo release.
- Repo dirty, không ở `main`, hoặc `main` lệch `origin/main`: bỏ nâng tự
  động, gửi `warn`; xem lý do trong journal.
- Không cài được `ops-notify` hoặc gửi lỗi: nội dung tin được ghi vào
  journal. Với thông báo release chưa nâng, script exit khác 0 để timer
  báo lỗi. Nếu đã bắt đầu nâng, lỗi gửi tin không kích hoạt rollback; nếu nâng thành công, exit khác 0 để timer báo
  lỗi gửi tin. Kiểm journal và gửi lại bằng tay khi cần.

**Chống trùng release:** file
`~/.local/state/hindsight/upgrade-notified` (hoặc `$XDG_STATE_HOME/hindsight/upgrade-notified`)
chứa từng dòng `<minor|major> <version>`, mode `0600`. Chỉ ghi sau khi `ops-notify` gửi thành công. Xoá dòng tương ứng nếu muốn gửi lại bản đó.
Các thông báo lỗi/rollback được phép lặp vì mỗi lần chạy là một sự kiện mới.
`--dry-run` chỉ in nội dung định gửi, không tạo file state hay lock.

**`python3` là bắt buộc** để parse JSON release và GHCR. Nếu thiếu,
`check-upstream.sh` dừng trước khi thực hiện thao tác khác.

**Khoá chạy đơn — DÙNG CHUNG với mọi script khác đụng tới DB/app.**
`server-setup/.ops.lock` (gitignored) là một khoá `flock` DUY NHẤT, được
`bin/check-upstream.sh`, `bin/upgrade.sh`, `bin/backup.sh`,
`bin/backup-r2.sh` và `bin/restore-db.sh` (kể cả `--drill`) cùng cầm
(`bin/lib/lock.sh`) — không script nào trong năm script này chạy chồng lên
script khác, bất kể lịch timer có tình cờ trùng giờ hay không.

- **Re-entrant trong một cây process:** `check-upstream.sh` tự chạy
  `upgrade.sh` làm con, và `upgrade.sh` (khi `--auto-rollback` cần) lại tự
  chạy `restore-db.sh` làm con của nó — cả ba cùng dùng một khoá. Process
  đầu tiên cầm khoá sẽ export `HINDSIGHT_OPS_LOCK_HELD=1`; mọi script con
  kế thừa biến môi trường này và **bỏ qua việc cầm khoá lại** — không thì
  tự deadlock với chính fd nó đang giữ. Khoá chỉ thật sự nhả khi process
  NGOÀI CÙNG (cái cầm khoá đầu tiên) kết thúc, tức là sau khi mọi script
  con đồng bộ đã chạy xong.
- **Chờ có giới hạn, không chờ vô thời hạn:** `flock -w
  ${HINDSIGHT_OPS_LOCK_TIMEOUT:-3600}` (mặc định 1 giờ — đủ trùm một lượt
  patch auto-upgrade kể cả khi phải auto-rollback). Hết giờ mà chưa cầm
  được thì in `could not acquire .ops.lock within ...s — another
  backup/restore/upgrade/check-upstream run is in progress` và `exit 1`
  ngay, không treo mãi.
- **`--dry-run` KHÔNG cầm khoá** (và vì vậy cũng không tạo file
  `.ops.lock`) — chế độ này chỉ đọc, không cần loại trừ lẫn nhau với gì cả.

**Mọi bước có thể treo đều có giới hạn thời gian RIÊNG, dù khoá chung
không bao giờ hết hạn.** `TimeoutStartSec=infinity` ở service chỉ an toàn vì
từng bước BÊN TRONG script tự chặn mình bằng `timeout`/`--max-time`, không
dựa vào systemd:

| Bước | Biến env (ghi đè được) | Mặc định |
|---|---|---|
| `git fetch`/`git push` (`check-upstream.sh`) | `HINDSIGHT_GIT_TIMEOUT` | 60s |
| mọi curl gọi GitHub API/GHCR (`check-upstream.sh`) | — | `--connect-timeout 10 --max-time 15` hoặc `30` (cố định) |
| `docker image pull` (`upgrade.sh`, bước 2/7) | `HINDSIGHT_PULL_TIMEOUT` | 600s |
| `bin/backup.sh`/`bin/backup-r2.sh` (`upgrade.sh`, bước 4/4b) | `HINDSIGHT_BACKUP_TIMEOUT` | 900s |
| `bin/restore-db.sh` trong auto-rollback (`upgrade.sh`) | `HINDSIGHT_RESTORE_TIMEOUT` | 900s |
| `hs stop`/`hs up -d`/`hs ps` (mọi nơi trong `upgrade.sh`, kể cả stop/recovery/verify) | `HINDSIGHT_HS_TIMEOUT` | 120s — gồm 75s grace để Hindsight 1.2.0 drain trên SIGTERM, còn dư 45s cho daemon |
| `bin/hs ready` (nội bộ, chính nó) | `HINDSIGHT_READY_TIMEOUT` | 60s (300s ở bước 7/7 lúc upgrade) — vòng lặp curl bên trong `bin/hs` |
| `bin/hs ready` (bọc ngoài, chặn hang TRƯỚC khi vòng lặp trên kịp chạy — ví dụ `docker compose port` đứng) | `HINDSIGHT_READY_OUTER_MARGIN` (cộng thêm vào `HINDSIGHT_HS_TIMEOUT`/budget phía trên) | +30s |
| `bin/smoke.sh` (bước `--smoke` sau khi lên version mới; timeout = smoke FAIL -> auto-rollback + tin Telegram) | `HINDSIGHT_SMOKE_TIMEOUT` | 600s — bao cả `hs url` lẫn mọi curl bên trong; quá hạn thì TERM, thêm 30s mà chưa thoát thì KILL |
| khoá `.ops.lock` (chờ cầm khoá) | `HINDSIGHT_OPS_LOCK_TIMEOUT` | 3600s |

Hết giờ ở bất kỳ bước nào trong số này đều `exit` khác 0 ngay — không bao
giờ treo mãi và chờ `systemctl stop` can thiệp.

**Auto-rollback hoạt động thế nào (và mất dữ liệu đến đâu):** giống đúng
quy trình rollback thủ công ở §8 — dừng `hindsight`, trả `version.env` về
version cũ, `bin/restore-db.sh --yes --no-start` đúng bản dump pre-upgrade,
`up -d` — chỉ khác là làm tự động thay vì in lệnh ra cho người chạy tay.
Một lỗi xảy ra TRƯỚC khi version.env bị đổi thì không cần rollback kiểu
dump-restore. Nếu hindsight ĐÃ bị dừng (bước backup thất bại) thì khởi động
lại nó trên version CŨ (không đổi gì). Nếu pull ảnh mới tự nó fail —
hindsight CHƯA từng bị dừng — thì không chạy `hs up -d` chút nào (không có
gì để khởi động lại); chỉ VERIFY nó vẫn đang khoẻ, nguyên trạng. Không có
flag nào (`upgrade.sh` chạy tay, không `--yes`/`--auto-rollback`) thì một
lỗi pull vẫn `exit 1` trần như trước giờ, không VERIFY/khởi động lại gì —
hành vi y hệt lúc chưa có cơ chế này. Mọi đường VERIFY (rollback thật, khởi
động lại, hoặc chỉ xác nhận không có gì thay đổi) đều kiểm cùng ba thứ
(không chỉ tin vào exit code của một lệnh): `version.env` ghi đúng version
cũ, tag image của container ĐANG CHẠY (`hs ps --format '{{.Image}}'
hindsight`) khớp version cũ, VÀ `/health` trả OK. `bin/upgrade.sh
--auto-rollback` phân biệt rõ hai kết quả bằng exit code:

| Exit code | Nghĩa |
|---|---|
| `0` | Upgrade thành công. |
| `2` | Upgrade fail, nhưng hindsight đã được VERIFY khoẻ trên version CŨ sau đó — có thể là rollback dump-restore thật (nếu lỗi xảy ra sau khi đã có bản dump), hoặc chỉ là khởi động lại (nếu lỗi xảy ra trước đó, không có gì để restore). |
| `3` | Việc VERIFY đó THẤT BẠI — trạng thái hindsight trên server không rõ/có thể hỏng, cần người can thiệp ngay. |

**Khoảng mất dữ liệu:** `bin/upgrade.sh` dừng `hindsight` TRƯỚC khi lấy bản
dump pre-upgrade (§8), nên bản dump đó là đúng-y trạng thái cuối của
version cũ — chưa mất gì tính đến lúc đó. Chỉ những ghi dữ liệu xảy ra SAU
khi version mới `up -d` trong CHÍNH lần chạy auto-upgrade đó (và trước khi
lỗi bị phát hiện) mới mất khi rollback — cửa sổ này không tích lũy qua
nhiều lần chạy, chỉ tồn tại trong một lần upgrade đang thất bại.

**Đọc journal:**
```bash
journalctl --user -u hindsight-upgrade-check -n 100 --no-pager
systemctl --user list-timers hindsight-upgrade-check.timer
systemctl --user start hindsight-upgrade-check    # chạy ngay, không đợi lịch
```

**Không `stop`/`restart` service này giữa lúc đang chạy.** Timer không có
`TimeoutStartSec` (vô hạn — dựa hẳn vào các giới hạn thời gian bên trong
script, không phải systemd, để không bao giờ bị `SIGTERM` giữa lúc đang
restore), nên một lượt chạy auto-rollback có thể kéo dài vài phút mà vẫn
bình thường. Trước khi `stop`/`restart` tay, kiểm xem có đang chạy không:

```bash
systemctl --user status hindsight-upgrade-check     # "active (running)"?
lslocks --output PID,COMMAND,PATH | grep -F .ops.lock # PID nào đang giữ khoá?
pgrep -af 'bin/upgrade.sh|bin/restore-db.sh'         # đang upgrade/restore?
```

**Tin Telegram nghĩa là gì:**

| Title / mức | Nghĩa |
|---|---|
| `Hindsight auto-upgraded to X.Y.Z` / info | Patch đã tự nâng xong, smoke test pass, `version.env` đã commit + push. |
| `Hindsight auto-upgraded to X.Y.Z but version.env commit failed` / warn | Upgrade + smoke pass, hindsight đang khoẻ trên `X.Y.Z` — nhưng `git commit` TRÊN SERVER tự nó lỗi (CHƯA có commit nào, khác với dòng dưới) — thường do thiếu `git config user.name`/`user.email`, hoặc hook `pre-commit`/`commit-msg` chặn. KHÔNG cần rollback — sửa git identity/hook rồi `add` + `commit` + `push` lại từ đầu (lệnh chính xác nằm trong tin Telegram). |
| `Hindsight auto-upgraded to X.Y.Z but version.env push failed` / warn | Upgrade + smoke pass, hindsight đang khoẻ trên `X.Y.Z` — commit `version.env` ĐÃ nằm sẵn ở local trên server (khác với dòng trên — commit đã thành công, chỉ push lỗi), chỉ việc PUSH lên `origin/main` lỗi. KHÔNG cần rollback, và **KHÔNG BAO GIỜ commit lại lần hai** — chỉ `git status`/`git log origin/main..HEAD` rồi `git pull --rebase origin main` (hoặc tự resolve) + `git push origin main` (lệnh chính xác nằm trong tin Telegram). |
| `Hindsight auto-upgrade to X.Y.Z failed (rolled back)` / warn | Patch tự nâng fail SAU khi đã có bản dump pre-upgrade, auto-rollback THÀNH CÔNG và đã được VERIFY (`upgrade.sh` exit `2`) — đã về version cũ, khoẻ; `version.env` KHÔNG đổi, không commit/push. Xem kết quả trong journal. |
| `Hindsight auto-upgrade to X.Y.Z not applied; old version verified running` / warn | Pull ảnh `X.Y.Z` thất bại (mạng, tag chưa publish, hoặc vượt `HINDSIGHT_PULL_TIMEOUT`) — stack KHÔNG bị đụng tới: hindsight chưa từng bị dừng, `version.env` không đổi, không có dump. `upgrade.sh` (exit `2`, `RECOVERY_KIND: untouched`) chỉ VERIFY (version.env + image `:<ver><suffix>` + `/health`) rằng version cũ vẫn chạy khoẻ — không restart gì cả. Tuần sau tự thử lại. |
| `Hindsight auto-upgrade to X.Y.Z not applied; old version could not be verified — manual action needed` / error | Như dòng trên (pull fail, stack không bị đụng tới) nhưng VERIFY version cũ lại fail (`upgrade.sh` exit `3`) — hindsight có thể đã có vấn đề từ trước; kiểm `bin/hs ps`/`bin/hs ready`/`bin/hs logs hindsight` tay NGAY. |
| `Hindsight auto-upgrade to X.Y.Z failed before changing anything (restarted OK)` / warn | Patch tự nâng fail SAU khi pull xong và đã dừng (hoặc thử dừng) hindsight, nhưng TRƯỚC khi `version.env` bị đổi — `hs stop` lỗi/timeout, hoặc chính bước backup pre-upgrade thất bại. Không có gì để rollback, không có dump nào; `upgrade.sh` (exit `2`, `RECOVERY_KIND: restarted`) đã khởi động lại hindsight và VERIFY nó vẫn khoẻ trên version cũ. |
| `Hindsight auto-upgrade to X.Y.Z failed AND rollback failed — manual action needed` / error | Patch tự nâng fail SAU khi đã có bản dump, và việc VERIFY auto-rollback cũng fail (`upgrade.sh` exit `3`, hoặc bất kỳ code lạ khác) — trạng thái hindsight KHÔNG RÕ, cần làm theo lệnh restore tay trong tin Telegram (đường dẫn bản dump pre-upgrade + lệnh §6/§8) NGAY. |
| `Hindsight auto-upgrade to X.Y.Z failed before changing anything AND the restart could not be verified — manual action needed` / error | Patch tự nâng fail TRƯỚC khi version.env bị đổi, VÀ việc VERIFY khởi động lại cũng fail (`upgrade.sh` exit `3`, không có dump) — kiểm `bin/hs ps`/`bin/hs up -d`/`bin/hs ready` tay NGAY. |
| `Hindsight X.Y.Z available (manual upgrade)` / info | Có bản MINOR/MAJOR mới — xem xét rồi tự chạy `bin/upgrade.sh X.Y.Z` khi sẵn sàng. |
| `Hindsight X.Y.Z available but auto-upgrade blocked (repo not clean)` / warn | Có patch mới nhưng repo trên server dirty / lệch `origin/main` — dọn repo (`git status`, `git pull`) rồi chạy tay `bin/upgrade.sh X.Y.Z`. |

Unit `hindsight-backup@.service` và `hindsight-upgrade-check.service` gửi Telegram khi thất bại; `hindsight-restore-drill.service` gửi cả khi thành công và thất bại. Backup thành công thường kỳ không gửi tin. Kiểm bằng `systemctl --user cat hindsight-restore-drill.service` rồi chạy drill tay và xem Telegram; lỗi unit xem `journalctl --user -u ops-notify@<unit>`.

---

## 9. Triệu chứng → nguyên nhân

| Triệu chứng | Nguyên nhân thật | Xử lý |
|---|---|---|
| Đổi env mà không có tác dụng | dùng `restart` thay vì `up -d` | `bin/hs up -d` |
| `bin/hs ready` fail ngay sau `up -d` | container cần vài giây để migration chạy xong | mặc định chờ tới 60s; `HINDSIGHT_READY_TIMEOUT=180 bin/hs ready` nếu cần lâu hơn |
| `hs up` báo thiếu secret và dừng | `secrets.env` thiếu file, tenant/UI key trống, hoặc thiếu key riêng cho OpenAI embeddings | điền `HINDSIGHT_API_EMBEDDINGS_OPENAI_API_KEY` theo §4.6; `bin/bootstrap.sh` sinh các secret nội bộ |
| `hs up` báo ChatGPT credentials thiếu | chưa chuyển credential hoặc plan scope chưa được cấp | làm lại §4.2; kiểm `bin/chatgpt-login.sh --status` |
| `hindsight-admin chatgpt login` báo `Fetching OpenAI JWKS returned HTTP 503` | OpenAI tạm thời không phục vụ JWKS | thử lại sau; kiểm `chatgpt status` thành công trên máy dev trước khi chuyển credential |
| Retain/recall báo refresh token invalid | session ChatGPT hết hiệu lực | đăng nhập lại trên máy dev, chuyển lại bằng `bin/chatgpt-login.sh`, sau đó `logout --local-only` trên máy dev |
| Retain/recall bị trì hoãn khi hết hạn mức Pro | ChatGPT plan đã hết usage trong chu kỳ | xem ChatGPT Settings → Usage; Hindsight hoãn retain/consolidation rồi thử lại sau 30 phút |
| Retain/recall lỗi với provider OpenAI | API key sai/hết quota | xem `bin/hs logs hindsight \| grep -i openai` |
| UI load được nhưng gọi API lỗi 401 | `HINDSIGHT_CP_DATAPLANE_API_KEY` lệch `HINDSIGHT_API_TENANT_API_KEY` | hai biến này PHẢI giống nhau trong `compose.yaml` (đã set cứng — nếu bạn tự sửa compose, đừng tách ra) |
| Recall vẫn chậm hoặc ít đúng hơn | OpenAI embedding lỗi/chậm hoặc RRF không dùng cross-encoder | xem log `hindsight`, đo latency và so kết quả truy vấn đại diện; xem §4.6 |
| Cùng lúc 3 app backup, máy chậm hẳn lúc 01:00-01:35 (giờ local server, xem §5) | Multica/Omnigent/Hindsight timer gần giờ nhau (đã lệch 5-15 phút có chủ đích, nhưng `RandomizedDelaySec` vẫn có thể trùng ngẫu nhiên) | `systemctl --user list-timers` xem giờ chạy thật; không phải lỗi, chỉ là trùng xác suất thấp |
| `site trả 502/530` | cloudflared chết hoặc container down | `systemctl --user status cloudflared-hindsight` → `bin/hs ps` |
| Backup R2 fail với `CreateBucket 403` | thiếu `RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true`, hoặc token R2 sai scope | xem §5 |
| `backup-r2.sh`/`restore-db.sh` báo "dump temp directory ... does not exist or is not writable" / "... is missing or not writable" | `TMPDIR`/`HINDSIGHT_BACKUP_TMPDIR` trỏ tới thư mục không tồn tại hoặc không ghi được (set tay thì script **không** tự `mkdir -p`, kể cả khi parent ghi được) | tự tạo thư mục đó trước (`mkdir -p` + quyền ghi), hoặc bỏ biến override để dùng mặc định `backups/tmp` — chỉ mặc định này mới tự tạo (xem §5) |
| `backup-r2.sh daily/weekly/monthly` báo "... it is XhYm old (limit: Yh) — the 6h tier looks broken" | tầng `6h` đã ngừng tạo bản mới lâu hơn `HINDSIGHT_BACKUP_STALE_HOURS` (mặc định 18h, so theo giây) | bản cũ đã được copy sang tầng đích rồi — không mất gì; tra tại sao `6h` ngừng (khoá `.ops.lock` kẹt, hết quota `/tmp` cũ, systemd timer không chạy — xem §5/§8b) rồi để `6h` chạy lại bình thường |
| `backup-r2.sh daily/weekly/monthly` báo "... has a timestamp ... in the future" | đồng hồ hệ thống tạo bản `6h` lệch so với đồng hồ máy chạy promote (lệch quá 5 phút) | đồng bộ giờ hệ thống (NTP) trên cả hai máy; không phải lỗi dump |
| `backup-r2.sh daily/weekly/monthly` báo "invalid HINDSIGHT_BACKUP_STALE_HOURS" | biến này bị set rỗng, không phải số, ≤ 0, hoặc > 8760 (1 năm) — set rỗng (`HINDSIGHT_BACKUP_STALE_HOURS=`) **không** được coi là "chưa set" | bỏ hẳn biến (unset) để dùng mặc định 18h, hoặc set một số nguyên trong khoảng 1-8760 |
| Timer không chạy sau khi SSH logout | chưa `loginctl enable-linger` | `bin/install-systemd.sh` tự kiểm tra, báo lỗi rõ nếu cần `sudo` làm thay |
| Diễn tập restore fail "table missing/empty" | xem §7 "Đọc kết quả thế nào" | |
| `check-upstream.sh` không gửi Telegram | `ops-notify` chưa cài hoặc gửi lỗi | cài từ Setup-Omnigent RUNBOOK §8, chạy `~/.local/bin/ops-notify --test`, xem `journalctl --user -u hindsight-upgrade-check` |
| `check-upstream.sh`/`upgrade.sh`/`backup.sh`/`restore-db.sh` báo "could not acquire .ops.lock" | một script khác trong cùng nhóm đang giữ khoá chung (§8b) lâu hơn timeout | `lslocks --output PID,COMMAND,PATH | grep -F .ops.lock` xem ai đang giữ khoá; đợi xong hoặc tăng `HINDSIGHT_OPS_LOCK_TIMEOUT` |
| `check-upstream.sh` báo thiếu `python3` ngay dòng đầu | `python3` không có trên `PATH` | cài `python3` (đã là dependency bắt buộc của `bin/install-systemd.sh`) |
| Patch mới nhưng tin Telegram báo "auto-upgrade blocked (repo not clean)" | repo trên server dirty hoặc `main` lệch `origin/main` | `git -C ~/hindsight status`, `git pull`/`git stash` rồi chạy tay `bin/upgrade.sh X.Y.Z` |
| Tin Telegram báo "...failed AND rollback failed — manual action needed" | upgrade fail sau khi có dump, và việc VERIFY auto-rollback cũng fail (`upgrade.sh` exit `3`) | làm theo lệnh restore tay trong tin Telegram NGAY (§6/§8), đừng đợi lần chạy tuần sau |
| Tin Telegram báo "...failed before changing anything AND the restart could not be verified" | upgrade fail TRƯỚC khi version.env đổi, và việc VERIFY khởi động lại cũng fail (`upgrade.sh` exit `3`, không có dump) | `bin/hs ps`/`bin/hs up -d`/`bin/hs ready`/`bin/hs logs hindsight` tay NGAY |
| Tin Telegram báo "...but version.env commit failed" | upgrade + smoke pass, nhưng `git commit` trên server tự nó lỗi — CHƯA có commit nào | hindsight đang khoẻ, không cần rollback — kiểm `git config user.name`/`user.email` và hook `pre-commit`/`commit-msg`, rồi `add`+`commit`+`push` lại theo lệnh trong tin Telegram |
| Tin Telegram báo "...but version.env push failed" | upgrade + smoke pass, commit đã có sẵn ở local — chỉ PUSH lên `origin/main` lỗi | hindsight đang khoẻ, không cần rollback, **ĐỪNG commit lại** — chỉ `git pull --rebase origin main` rồi `git push origin main` theo lệnh trong tin Telegram |
| Muốn xem compose đã resolve image/port/volume đúng chưa | `hs config` (không flag) in MỌI secret đã resolve ra stdout | chỉ dùng `hs config --services` hoặc `hs config --quiet` (validate, không in secret); hai flag này cố ý là lựa chọn DUY NHẤT được cho phép |
| `restore-db.sh` báo `ERROR: this dump creates ~N tables/indexes/sequences/constraints ... max_locks_per_transaction` (chặn TRƯỚC import thử) | dump có quá nhiều object cần tạo trong MỘT transaction (`psql -1` — xem §6) so với `max_locks_per_transaction` đang cấu hình trên `db` | xem §6 "Lock-table capacity"; nếu đây là restore hợp lệ (không phải dump hỏng), tăng `max_locks_per_transaction` trong `compose.yaml` rồi recreate `db` như §6 chỉ, đo lại dung lượng bảng khoá bằng lệnh `show` trong §6 trước khi restore lại |
| App thật (không liên quan restore) tự lỗi Postgres `out of shared memory` / HINT `max_locks_per_transaction` | nhiều session cùng truy vấn một bảng có rất nhiều index (planner khoá `AccessShareLock` lên MỌI index của bảng, không chỉ index được chọn) — số bank/index càng tăng, càng dễ xảy ra ngay cả khi không có restore nào chạy | xem §6 "Lock-table capacity" để tăng `max_locks_per_transaction`; đây là tăng dư địa (headroom), không phải fix vĩnh viễn — số index tăng theo số bank nên có thể tái diễn |

**Đọc log đúng chỗ:**
```bash
bin/hs logs --timestamps --since 10m hindsight | grep -iE 'ERR|WRN'
journalctl --user -u cloudflared-hindsight -n 50 --no-pager
journalctl --user -u 'hindsight-backup@*' -n 50 --no-pager
```

---

## 10. Không bao giờ commit

- `secrets.env` (API key OpenAI, API key Hindsight, mật khẩu Postgres, mật
  khẩu UI, credential R2).
- `backups/` (chứa dump DB — cùng mức nhạy cảm với chính DB).
- Credentials JSON của cloudflared (`~/.cloudflared/*.json`) — không nằm
  trong repo này, sống hẳn ngoài `~/hindsight`.
- `~/.cloudflared/hindsight-config.yml` **đã điền UUID thật** — bản trong
  git (`server-setup/cloudflared/config.yml`) chỉ là template với
  placeholder, không bao giờ sửa nó để chứa UUID/credentials thật rồi commit.

**Secret không bao giờ nằm trong argv của process** (đọc được bởi bất kỳ
user nào trên máy qua `ps`/`/proc/<pid>/cmdline`, không chỉ qua `git`):
`smoke.sh`/`restore-db.sh --drill-full` gửi API key cho `curl` qua `-K -`
(đọc config từ stdin) chứ không phải `-H`; mật khẩu Postgres cho
`docker compose run` qua `-e TEN_BIEN` (chỉ tên, giá trị lấy từ environment
của process, không phải `-e TEN_BIEN=giá_trị`). Nếu bạn thêm lệnh mới gọi
`curl`/`docker`/`psql`/`rclone` với một secret, giữ đúng hai khuôn này.

Repo là private (`github.com/tkhieu/Setup-Hindsight`), nhưng vẫn áp dụng
quy tắc như mọi repo secret khác: review `git status`/`git diff` trước khi
commit, đặc biệt sau khi chạy `bin/bootstrap.sh` hoặc sửa `secrets.env`.
