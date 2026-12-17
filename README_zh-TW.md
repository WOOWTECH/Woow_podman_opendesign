# Woow OpenDesign：rootless Podman（Quadlet + systemd）部署

[![Podman](https://img.shields.io/badge/Podman-%E2%89%A54.9%20rootless-892CA0)](https://podman.io)
[![OD](https://img.shields.io/badge/OpenDesign-0.24.1-blue)](https://github.com/nexu-io/od)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)

[English](README.md) · **繁體中文**

共用的 WoowTech OpenDesign core（`ghcr.io/woowtech/open-design-core`，以 digest 釘版：OpenDesign 0.24.1，
與 PaaS 服務和 Home Assistant add-on 相同）加上 headless 匯出管線（Chromium + Playwright + CJK 字型）與
四個內建 agent（**Claude Code、Codex、Pi、OpenCode**），以 rootless Podman
[Quadlet](https://docs.podman.io/en/v4.9.3/markdown/podman-systemd.unit.5.html) 單元在 `systemd --user`
下執行；前面有一個 **nginx** 負責 gzip、快取、SSE/WebSocket 轉發、PDF 匯出橋接，以及登入對話框。

**獨立運作。** 不與其他部署共用 volume、憑證或 agent 執行檔，除了自己的設定檔外不掛載你家目錄的任何東西。

> **Docker 或 podman-compose 使用者：** 3.0.0 已移除 compose 檔。最後一版保留在 tag
> [`compose-final`](https://github.com/WOOWTECH/Woow_podman_opendesign/tree/compose-final)，該 tag 不再
> 維護，且會在所有網路介面上、無任何憑證檢查地提供 UI。上游本身也有 `deploy/docker-compose.yml`。

## 安裝內容

| | |
|---|---|
| **UI** | 預設 `http://127.0.0.1:7456`，由 nginx 單元提供。**預設啟用 Basic 認證**：使用者 `open-design`，密碼為產生的 API token。 |
| **Daemon** | `open-design`（單元 `open-design.service`），本機建置的映像 `localhost/woow-open-design:<VERSION>`，在自己的網路 namespace 內監聽 `127.0.0.1:7457`。 |
| **nginx 前端** | `open-design-nginx`（單元 `open-design-nginx.service`），釘版 `nginx:1.30.4-alpine`，加入 daemon 的 namespace（`Network=container:open-design`），隨 daemon 一起啟停。 |
| **資料** | 單一 volume `open-design_open_design_data`（`/app/.od`）：專案、`app.sqlite` 以及位於 `$HOME=/app/.od/home` 的 agent 登入資料。 |
| **資源限制** | `PidsLimit` 512 / 128 與記憶體、CPU 限制現在真的生效。podman-compose 1.0.6 會默默忽略 `pids_limit`，所以 compose 部署其實跑在 2048 的預設值。 |
| **Rootless** | daemon 與 terminal 用 `UserNS=keep-id:uid=1001,gid=1001`；MCP 伺服器以 podman 預設對應的 uid 10001 執行，在主機上是一個 subordinate uid。唯讀根檔案系統、`NoNewPrivileges`，`/tmp` 為 tmpfs。 |

> **憑證檢查在哪裡。** 上游的 `OD_API_TOKEN` 只對**非 loopback** 來源強制
> （`apps/daemon/src/api-token-auth.ts`；桌面 UI 流程依賴此豁免）。nginx 永遠是從 loopback 連到 daemon，
> 所以單靠 token 從來就保護不了 `:7456` — 包含會回傳供應商金鑰的 `/api/models-config`。因此現在由 nginx
> 要求憑證（密碼就是同一個 token），豁免路徑只有 `/api/health` 和以專案 UUID 讀取專案檔案。

## 需求

- 有 systemd 與 cgroup v2 的 Linux。已在 Ubuntu 24.04 測試。
- Podman 4.9 以上、rootless（`keep-id:uid=…` 需 4.3+），另需 `openssl` 與 `curl`。
- 擁有容器的使用者需以一般登入工作階段操作，並啟用 linger（install.sh 會處理）。
- 建置約需 6 GB 磁碟（上游基底約 1.2 GB、Chromium/字型/npm 層約 1 GB，加上 build cache），daemon 約
  2 GB 記憶體；PDF 匯出時會接近上限。
- 一個空閒埠，預設 7456。

## 安裝

```bash
git clone https://github.com/WOOWTECH/Woow_podman_opendesign.git
cd Woow_podman_opendesign
scripts/install.sh                           # 第一次：建立設定檔後停下讓你檢查
nano ~/.config/open-design/open-design.env   # 至少要填 OD_ALLOWED_ORIGINS
scripts/install.sh                           # 建置、產生單元、驗證、啟動、smoke
```

第一次會用 `Dockerfile.full` 建置 `localhost/woow-open-design:$(cat VERSION)`，在小型主機上約需 10-20
分鐘；`WOOW_OD_BUILD_CPUS`（以及 `nice`）可避免建置搶走其他服務的資源。接著在
`http://127.0.0.1:7456/` 登入：

```bash
podman secret inspect --showsecret --format '{{.SecretData}}' open-design-api-token   # 私人終端機
```

| 選項 | 作用 |
|---|---|
| `--accept-defaults` | 第一次執行時直接採用範例設定繼續。 |
| `--set KEY=VALUE` | 先寫入設定（可重複），例如 `--set WOOW_OD_PORT=27456`。 |
| `--no-build` / `--rebuild` | 略過建置（該 tag 必須已存在）／強制重新建置目前的 tag。 |
| `--rotate-token` | 產生新的 API token，重新推導瀏覽器密碼並重啟。 |
| `--dry-run` | 只產生與驗證、列出會變更的內容，不動任何東西。 |

重複執行 `install.sh` 是安全的：沒有變更時不會重啟任何東西。

## 設定

編輯 `~/.config/open-design/open-design.env`，再執行一次 `scripts/install.sh`。env 檔不是單元，因此安裝程式
會記錄它的雜湊，檔案有變時才重啟 daemon。

裝有 WOOWTECH Cockpit 的主機，也可以在 **工具 → 應用軟體 → OpenDesign → 設定** 修改 Agent Connect
（`WOOW_OD_PASEO`、`OPENDESIGN_PASEO_ORIGIN`）與允許的來源網址（`OD_ALLOWED_ORIGINS`）：頁面經由
`scripts/settings.py` 執行共用的設定引擎（`scripts/lib/woow_app_settings.py`，與 Woow_cockpit `app-settings/`
逐位元組相同），欄位定義在 `config/settings.json`。允許的來源網址存檔後只重新啟動 `open-design.service`；
Agent Connect 的兩個項目會在背景重新執行 `scripts/install.sh`，同樣經過它的檢查，檢查不通過時變更不會生效，
原因寫在頁面的套用紀錄。`install.sh` 會把這份 checkout 的路徑記在 `~/.config/open-design/package-dir`，頁面
才找得到。AI 供應商金鑰仍在 Models 頁面設定。

| 鍵 | 預設 | 說明 |
|---|---|---|
| `OD_ALLOWED_ORIGINS` | `http://127.0.0.1:7456,http://localhost:7456` | 所有會用來開啟 UI 的 `scheme://host:port`。缺少的來源會在資料路由回 `403 {"error":"Cross-origin requests are not allowed"}`，但 UI 仍會顯示。`install.sh` 會檢查格式，且缺少本機來源時拒絕繼續。 |
| `WOOW_OD_BIND` | `127.0.0.1` | UI 埠發布的位址；`all` 同時涵蓋 IPv4 與 IPv6。 |
| `WOOW_OD_PORT` | `7456` | UI 的主機埠。 |
| `WOOW_OD_AUTH` | `basic` | `off` 會關閉 nginx 的憑證檢查。除非 `WOOW_OD_BIND` 是 loopback，否則 `install.sh` 會拒絕：`/api/models-config` 會回傳你的供應商金鑰。只適用於前面已有認證代理或 SSH 通道的情境。 |
| `WOOW_OD_MEMORY` / `WOOW_OD_CPUS` | `4g` / `2` | daemon 容器的限制。 |
| `WOOW_OD_BUILD_CPUS` | 空 | 映像建置的 `--cpuset-cpus`，例如 `0-2`。 |
| `NODE_OPTIONS` | `--max-old-space-size=1536` | Node heap，需低於 `WOOW_OD_MEMORY`。 |
| `OD_BYOK_RUNTIME` | `pi` | 自備金鑰（BYOK）的 API 模型預設由 Pi 執行。需要相容模式時可切回 `opencode`。 |
| `DEEPSEEK_API_KEY`、`ANTHROPIC_API_KEY`、`OPENAI_API_KEY` | 空 | 選用的 BYOK 金鑰，也可在 Models 頁面設定。 |

### 憑證

| Podman secret | 內容 |
|---|---|
| `open-design-api-token` | API token，同時也是瀏覽器使用者 `open-design` 的密碼；安裝時產生。 |
| `open-design-htpasswd` | nginx 檢查用的 apr1 雜湊，由該 token 推導（salt 為決定性值，token 沒變就不會變）。 |

以 `scripts/install.sh --rotate-token` 同時輪替兩者。

## 登入 agent

[啟用 Agent Connect](#paseo-與-omnigent) 後，開啟 **Agent Connect → CLI 帳號登入**
（`/paseo/setup/`）。即使 Paseo 服務尚未啟動，也能登入。

- **Claude Code** 按「登入 Claude Code」，前往官方頁面授權。若官方顯示授權碼，回到此頁貼上完整代碼並送出。
- **Codex CLI** 按「使用 ChatGPT 登入」，複製裝置碼，到 ChatGPT 官方頁面輸入並授權，再回來查看進度。

登入設定由整個工作區共用。確定要更換帳號時才按「確認重新登入」。請勿分享登入連結或代碼。
「收起」會隱藏畫面上的資訊，「取消登入」會停止等候。登入後請另行確認模型是否可用。

登入資料在資料卷內，重啟和升級後仍會保留。也可以從網頁終端 `/console/` 登入，或在主機執行以下指令。

```bash
podman exec -it open-design bash
claude                     # 接著輸入 /login
codex login --device-auth
pi                         # 接著輸入 /login
```

BYOK 模型在 OpenDesign 的 **Settings → API providers** 設定。備份內含 agent 登入資料，請比照密碼保管。

### 切換 BYOK 執行引擎

Podman 4.6.0 使用核心映像 `20261215.0913`（[固定的 digest](Dockerfile.full)）。

切換前須先升級至同時支援兩種 BYOK 引擎的核心映像。原版 4.3.1 的 BYOK 只支援 OpenCode。
升級後，舊 env 檔若沒有這個設定，會沿用映像預設的 Pi。API 的 agent ID 維持 `byok-opencode`，
原有的 CLI 選擇、供應商設定和資料卷都會保留。每次變更會重啟 daemon，請先等執行中的工作結束。

```bash
scripts/install.sh --no-build --set OD_BYOK_RUNTIME=opencode  # 在同一版本切回 OpenCode
scripts/install.sh --no-build --set OD_BYOK_RUNTIME=pi        # 準備好後再切回 Pi
```

請在目前安裝的版本目錄中，依需要選一行執行。完整的 smoke 測試會檢查 `/api/agents` 中的 BYOK
代理是否可用，以及串流格式是否符合設定（Pi 為 `pi-rpc`，OpenCode 為 `json-event-stream`）。
請另行確認模型能實際回覆。兩個 CLI 各自保存工作階段，自訂 API 用戶端切換引擎時也要傳送對話歷史。

## 外掛側邊欄

從側邊欄切換終端機（`/console/`）、MCP 管理頁（`/mcp-admin/` 及子頁）、Agent Connect
（`/paseo/setup/`）和 Omnigent 設定（`/settings/omnigent`）。停用 Paseo 時，側邊欄會停用
該連結。直接開啟設定頁時，有無尾斜線都會回傳 503。瀏覽器會顯示側邊欄和返回工作區的連結，
純文字用戶端會收到原本的啟用說明。

手機直向或橫向時，點按外掛名稱即可開啟選單。從 Terminal 切換到其他外掛會另開分頁，保留終端連線。
工具列可複製選取內容或目前畫面、清除本機畫面與回捲紀錄，以及切換全螢幕或展開至視窗大小。

nginx 會在 OpenDesign 單頁應用程式的各個入口載入共用導覽，支援站內切換。專案預覽和原始檔案不會注入腳本。
使用 Omnigent 時，外層反向代理須保留瀏覽器送出的 Host，並將實際使用的完整來源網址（含非預設連接埠）
列入 `OD_ALLOWED_ORIGINS`。改用未列入的測試埠可能收到 403。

## MCP 伺服器

內建伺服器有 15 個工具，與 PaaS 服務和 Home Assistant add-on 相同，預設全部開啟。`create_project` 和
`send_message` 會啟動 agent 執行，消耗該 agent 帳號的額度；`delete_project` 會刪除專案。不要的工具請到
`/mcp-admin/` 關閉，token 也在那裡顯示、輪換或撤銷。

```
網址    http://127.0.0.1:7456/mcp
Header  Authorization: Bearer <token>
```

連接埠 8081 沒有發佈：用戶端經由 `WOOW_OD_PORT` 上的 nginx 連線，所以可連範圍就是 `WOOW_OD_BIND` 允許的範圍。
備份內含 token，還原到別台主機後請輪換。

## Paseo 與 Omnigent

**Paseo**（預設關閉）讓 Paseo 手機 App 操作這個容器裡的 Claude Code、Codex 與 Pi。它需要一個 HTTPS
網址，例如掛在 Cloudflare Access 後面的 Cloudflare tunnel 主機名稱，或 `tailscale serve` 的名稱：

```bash
scripts/install.sh --set WOOW_OD_PASEO=on --set OPENDESIGN_PASEO_ORIGIN=https://od.example.com \
  --set OD_ALLOWED_ORIGINS=http://127.0.0.1:7456,http://localhost:7456,https://od.example.com
```

接著在 OpenDesign 打開 Agent Connect 卡片（或 `https://od.example.com/paseo/setup/`），在那裡登入 agent 並配對
App。沒有同時列在 `OD_ALLOWED_ORIGINS` 的 `https://` 網址，或 `WOOW_OD_AUTH=off` 時，`install.sh` 會拒絕
`on`。bridge 在 daemon 旁邊執行，不帶 API token，監聽 loopback 的 7460，前面是和 UI 相同的登入。它的狀態
與配對資料在資料 volume 裡，所以備份會包含它們。需要對外連到你所選用戶端目標的 relay（`relay.paseo.sh`、
`relay.woowtech.io` 或 `relay.apporo.ai`）的 HTTPS。

在 **Agent Connect** 設定頁選擇要配對的用戶端，包括官方 Paseo App 或網頁版（`app.paseo.sh`）、
woowtech smart（`smart.woowtech.io`）或 apporo smart（`smart.apporo.ai`），再從該 App 配對。每個目標有自己的
relay 與主機品牌，不要把某個目標的連結貼進另一個 App。選擇目標只會儲存選擇：要停止再啟動服務才會生效，待套用
期間設定頁不會產生連結。Claude Code、Codex、Pi 與 OpenCode 都能在 App 裡使用。同一段對話可以在該 agent 的
模型之間切換，對話紀錄會保留；換別的 agent 要開新分頁，原本的分頁仍保有各自的對話。Copilot、Antigravity 與
Muse Code 顯示 Error，因為這個映像沒有安裝它們。

**放在 Cloudflare tunnel 後面時。** Cloudflare Access 會把沒有瀏覽器登入的請求導到它的登入頁，包括 MCP
用戶端、`curl`，以及 Paseo bridge 自己的 API 呼叫。不開 Access 時，UI 的 Basic 登入是唯一的憑證檢查，而
它也保護 `/console/`（一個 shell）。Cloudflare 的瀏覽器完整性檢查會以 error 1010 拒絕某些預設的 User-Agent，
例如 Python 的 `urllib`：MCP 用戶端經由 tunnel 拿到 403、從 `127.0.0.1` 卻正常時，請給它自己的 `User-Agent`。

**Omnigent** 每次安裝都有：設定 → Omnigent，或 Omnigent 卡片。填入這個容器連得到的 `https://` Omnigent
伺服器網址和該伺服器上的帳號，這個容器就會成為那台伺服器上的一台機器。請用不具管理權限的專用帳號：
那台伺服器上能開 session 的人，在這裡會得到 agent 使用者的 shell。中斷連線不會撤銷伺服器上的授權，
備份也會包含這台主機的身分。

## 驗證

```bash
tests/smoke.sh            # 單元、健康、埠、資源限制、rootless／唯讀、認證、來源檢查、
                          # 匯出橋接、gzip 與快取、namespace、密碼外洩檢查
tests/smoke.sh --quick    # 只檢查單元、健康、埠與 /api/health
```

從其他機器連線請用 `ssh -L 7456:127.0.0.1:7456 <host>`，再開啟 `http://127.0.0.1:7456/`。

## 升級

```bash
git pull
scripts/upgrade.sh
```

升級會先備份資料，為單元與受管理的 nginx 檔案建立快照，再執行 `install.sh` 和完整的 smoke 測試。
Agent Connect 0.3.2 保持 Paseo 0.17.5，映像內建的 runtime 修訂號已改成 `0.17.5-r2-17794edecfc3`。
即使設定頁顯示相同的 Paseo 版本，也要使用新版映像。測試會核對三個容器的映像、內建 runtime 與 nginx
實際送出的檔案。詳見[升級驗證](docs/agent-connect-upgrade.md)。失敗時放回原本的單元與檔案，也就回到
先前的映像 tag（每個 VERSION 都有自己的 tag，所以舊映像仍在）。daemon 會把 `app.sqlite` 向前遷移，
若要跨資料格式回復，還需要用 `scripts/restore.sh` 還原升級前的封存檔。

## 備份與還原

```bash
scripts/backup.sh                    # 停止 daemon、匯出資料 volume、計算校驗碼
scripts/backup.sh --hot              # 不停止（app.sqlite 可能寫到一半）
scripts/restore.sh --archive ~/.local/share/woow-backups/open-design/backup-<ts>/open-design_open_design_data-<ts>.tar --confirm-restore open-design
```

備份存於 `~/.local/share/woow-backups/open-design/`（檔案 0600、目錄 0700，附 `SHA256SUMS`）。還原會停止
整組服務、保留一份還原前副本、取代 volume，並重新做 smoke 檢查。

## 解除安裝

```bash
scripts/uninstall.sh                          # 移除單元；保留 volume、網路、secrets、設定
scripts/uninstall.sh --purge                  # 另外刪除它們（需輸入 "open-design" 確認），並先做最後備份
scripts/uninstall.sh --purge --purge-images   # 再移除本機建置的映像
```

`--purge` 是唯一會刪除資料的指令，而且會同時刪掉你的專案**與** agent 登入資料（兩者在同一個 volume）。

## 從 podman-compose 部署遷移

`scripts/migrate-legacy.sh` 會把執行中的 podman-compose／docker-compose `open-design` 專案（容器
`open-design` 與 `open-design-nginx`，兩者都在 **host** 網路上，volume
`open-design_open_design_data`，以及從建置目錄 bind-mount 進去的 `nginx.conf` 與
`od-export-bridge.js`）搬到本倉庫的 Quadlet 單元。

volume 名稱不變（`VolumeName=open-design_open_design_data`），所以專案、`app.sqlite` 與 OpenCode 憑證
是**原地沿用**，不做任何複製。舊容器會保留給 `--rollback`。

```bash
scripts/migrate-legacy.sh --dry-run                  # 只做檢查與產生單元，不改任何東西
scripts/migrate-legacy.sh --prepare-only             # 再加上 secrets 與「映像建置」；不停機
scripts/migrate-legacy.sh                            # 正式切換
scripts/migrate-legacy.sh --status                   # 顯示記錄下來的狀態
scripts/migrate-legacy.sh --rollback                 # 回到舊的 compose 堆疊
```

常用選項：`--legacy-dir DIR` 把舊建置目錄的 compose 檔與 `.env` 封存進備份；`--bind ADDR`／`--port N`／
`--auth basic|off` 可覆寫自動推導出來的曝光方式；`--suffix S` 指定保留容器的名字；`--force-capture` 讓
本來可以改名的主機改走 capture 路徑；`--no-cold-copy` 略過冷 `podman volume export`；
`--allow-version-change` 允許 OpenDesign 次版本不同。

**有兩件事是刻意改變的**，因為那正是本倉庫做 Quadlet 轉換的理由；腳本在切換前與結束時都會說明：

| | compose（host 網路） | Quadlet |
|---|---|---|
| 前端 | 監聽**所有**介面 | 發布在 `127.0.0.1`（`--bind all` 可維持原本的可及範圍） |
| daemon | 在主機上佔用 `127.0.0.1:7457` | 在容器自己的網路命名空間裡；主機上的那個埠消失 |
| 憑證 | **完全沒有** | HTTP Basic，使用者 `open-design`，密碼為 API token |

`--auth off` 只有在前端維持 loopback 時才會被接受：`/api/models-config` 會回傳已設定的供應商金鑰。舊的
`OD_DISABLE_API_AUTH=1` **不會**被沿用——Quadlet 的 daemon 對 loopback 來源免驗（nginx 永遠只是
loopback），其餘一律檢查 token。

**映像在準備階段建置，不在切換期間。** 建置 `localhost/woow-open-design:<VERSION>` 在小型主機上需要
10–20 分鐘；趁舊堆疊還在服務時先建好，才能把停機縮短到一次容器重啟的長度，之後 `install.sh` 會以
`--no-build` 呼叫。

**資料從哪裡讀。** 全部取自**執行中的容器**：在 `woowtechopenclaw` 上，實際部署的目錄
（`~/od-podman-align`）根本不是 git 倉庫，也不是本倉庫描述的那一份。`OD_ALLOWED_ORIGINS`、
`NODE_OPTIONS`、`OD_CODEX_SANDBOX`、BYOK 供應商金鑰與 `OD_API_TOKEN` 取自 daemon 的環境變數；
`WOOW_OD_MEMORY` 與 `WOOW_OD_CPUS` 取自它的 `HostConfig`。**主機連接埠取自 bind-mount 進去的
`nginx.conf` 裡的 `listen` 指令**：使用 host 網路時 podman 完全不會記錄任何連接埠對應，那個檔案是這個
堆疊究竟服務在哪個埠的唯一依據。若來源清單裡沒有 `http://127.0.0.1:<port>` 會自動補上，否則 daemon 會
對每一條資料路由回 403。

**API token 會被沿用**到 `open-design-api-token` secret（只要舊堆疊有一個可用的），讓 API 客戶端繼續
可用；它同時也是瀏覽器登入密碼。可用
`podman secret inspect --showsecret --format '{{.SecretData}}' open-design-api-token` 讀出。

**你的 `nginx.conf` 與 `od-export-bridge.js` 會被本倉庫的版本取代。** 兩個舊檔案都會封存進備份；若內容
不同，會在旁邊寫出 unified diff 並提出警告。在建置目錄不是 git 倉庫的主機上，這是原本內容的唯一紀錄。

**它拒絕而不猜測的情況。** 舊容器不存在或沒在執行；舊容器已由本單元管理；Quadlet 單元已經安裝；volume
名稱與 `open-design-data.volume` 釘住的不同（沿用會安靜地開在空的 `app.sqlite` 上）；`nginx.conf` 讀不到
或其 `listen` 指令彼此不一致；有別的容器佔用同一個主機連接埠；舊堆疊停止後連接埠仍被綁住；OpenDesign
次版本不同；在可路由位址上使用 `--auth off`；以及已經記錄過切換後再跑第二次。

**舊容器如何保留**（STANDARD 7a）。要嘛改名為 `<name>-legacy-<suffix>` 並保持停止，要嘛——當
`podman-restart.service` 已啟用**且**某個舊容器的重啟策略剛好是 `always` 時——先 capture 進備份目錄再
移除。`ql_rollback_strategy` 依主機的真實狀態判斷，絕不看主機名稱。兩個容器目前都是 `unless-stopped`，
所以兩台主機都判定為 `rename`；`--force-capture` 用來演練另一條路徑。兩者都不使用 `--commit`：
`open-design` 以 `--read-only` 執行，根本沒有可寫層可失去，而 `open-design-nginx` 是原廠 nginx 映像。

**備份內容**（`~/.local/share/woow-backups/open-design/migrate-<時間戳>/`，0700）：`inspect.json`、舊的
`nginx.conf` 與 `od-export-bridge.js`（以及與本倉庫版本的 `.diff`）、舊的 compose 檔與 `.env`、資料
volume 的冷 `podman volume export`、`volume-fingerprints`、`precheck.txt` 與 `SHA256SUMS`；走 capture
路徑時另有 `legacy-container/`。

**沿用會被證明，而不是假設。** volume 的 `CreatedAt`，以及它的目錄與 `app.sqlite` 的磁碟 inode，會在切換
前記錄、在 `install.sh` 之後比對。不一致時遷移失敗並自動回復，而不是報告一個健康但坐在空資料庫上的
OpenDesign。

**停機時間**由腳本自行量測（從停止舊堆疊到 `install.sh` 返回），結束時印出，並記錄成 `--status` 裡的
`DOWNTIME_S`。

### 回復

```bash
scripts/migrate-legacy.sh --rollback
```

它會停止並移除 Quadlet 單元（資料 volume 與 secrets 都保留，因為兩邊共用），移除本倉庫單元留下的容器，
把舊容器帶回來——改名回去，或是從 capture 以原本的重啟策略與 host 網路重建——先啟動 daemon 再啟動前端，
然後等待舊連接埠的 `/api/health`。切換失敗時會自動回復，除非指定了 `--no-auto-rollback`。留下來的空
Quadlet 網路無害，可用 `podman network rm open-design` 移除。

### 觀察期結束後

Quadlet 堆疊穩定執行一段時間之後，移除舊容器——**先移除 nginx**，因為 `open-design-nginx` 建立時帶著
`--requires=open-design`，podman 會拒絕移除被別人依賴的容器：

```bash
podman rm open-design-nginx-legacy-<suffix> open-design-legacy-<suffix>
```

接著若沒有其他用途，移除舊建置目錄那個映像標籤。遷移備份請保留到確認無虞為止。

## 檔案

```
Dockerfile.full runtime/ rootfs/   映像建置輸入（未變動）
VERSION                            本機映像 tag；單元與 CI 都以它為準
quadlet/                           帶 @@VAR@@ 標記的 Quadlet 單元；quadlet/render-vars 為白名單
config/nginx.conf                  前端：gzip、快取、SSE、認證 include、匯出橋接
config/nginx-auth.{basic,off}.conf 安裝為 ~/.config/open-design/nginx-auth.conf
config/od-export-bridge.js         注入 <head>，讓 UI 的 PDF 按鈕改打 headless 路由
config/od-plugins.{js,css}         共用側邊欄檔案，沿用 UI 登入保護，由 /_woow/ 提供
config/open-design.env.example     ~/.config/open-design/open-design.env 的範本
config/settings.json               Cockpit 設定頁的欄位（應用設定協定 v2）
scripts/                           install、upgrade、uninstall、backup、restore
scripts/settings.py                Cockpit 設定頁的進入點；執行 scripts/lib/woow_app_settings.py
scripts/migrate-legacy.sh          沿用執行中的 compose 部署；含 --rollback、--status
scripts/legacy-helpers.sh          migrate-legacy.sh 專用的輔助函式（刻意不放進 common.sh，後者在四個
                                   倉庫之間的設定區塊以下是逐位元組相同的）
scripts/lib/                       內嵌的 quadlet-lib 與設定引擎（請勿修改；CI 會檢查兩者的雜湊）
tests/dryrun.sh                    產生單元 + Quadlet 4.9.3 dry-run + systemd-analyze verify（CI 與本機）
tests/smoke.sh                     主機上的安裝後檢查
tests/lint-repo.sh                 憑證掃描、VERSION 一致性、認證邊界不變條件（CI）
tests/app-settings.sh              以拋棄式家目錄與替身 systemd 驗證設定頁協定（CI）
tests/migrate-model.sh             釘住遷移行為：兩條回復路徑、依賴順序、讀取 host 網路堆疊、沿用證明
                                   （podman 與 systemctl 皆為測試替身）
docs/plans/                        設計歷史（host 網路的 compose 佈局已被取代）
```

## 疑難排解

| 症狀 | 檢查 |
|---|---|
| 瀏覽器要求密碼但你沒有 | `podman secret inspect --showsecret --format '{{.SecretData}}' open-design-api-token`，使用者 `open-design`；或用 `scripts/install.sh --rotate-token` 輪替。 |
| UI 顯示得出來，但每個操作都 403 | 你開啟的來源不在 `OD_ALLOWED_ORIGINS`，補上後執行 `scripts/install.sh`。 |
| PDF 按鈕回 501 | 匯出橋接沒被注入：檢查 `config/nginx.conf` 與 `podman logs open-design-nginx`。 |
| nginx 一直重啟 | 它活在 daemon 的 namespace：`journalctl --user -u open-design-nginx.service -n 50`，並確認 `open-design.service` 是啟動的。 |
| 建置太慢或拖垮主機 | 設 `WOOW_OD_BUILD_CPUS=0-2`，或建置一次後把映像複製到其他主機。 |
| 登出或重開機後單元消失 | `loginctl show-user $USER -p Linger` 必須是 `yes`。 |
