# QEMU backend（遠端 KVM 主機）

`scripts/backends/qemu.sh` 已實作：VM 跑在一台當 KVM 主機用的 ARX 裝置上，由 repo 的
`arx-os-installer/hack/qemu-device.sh` 啟動，`arx-vm` 從 Mac 透過 SSH 操作。本頁記錄在實驗室
x86 KVM 主機（`<host>`，見 [qemu-host.md](qemu-host.md#known-hosts)）上實際跑過的流程、量到的數據，
以及對應的 `arx-vm` 指令。同一份腳本也支援 aarch64 主機（dgx-spark），差異見 [§8.3](#83-arch-自動選擇amd64--arm64)。

- 主機的挑選、探測、安裝套件：[qemu-host.md](qemu-host.md)
- repo 的 `test/qemu` 測試怎麼在主機上跑：[qemu-repo-tests.md](qemu-repo-tests.md)
- vTPM／EK 的規則（跟 backend 無關）：[vtpm-ek.md](vtpm-ek.md)

## 目錄

- [1. 架構](#1-架構)
- [2. 設定](#2-設定)
- [3. 指令對照](#3-指令對照)
- [4. 端到端流程](#4-端到端流程)
- [5. Snapshot 與 restore](#5-snapshot-與-restore)
- [6. 試升驗證 job](#6-試升驗證-job)
- [7. 主機守則](#7-主機守則)
  - [7.1 guest 拉 image 遇到 DNS 失敗的排查](#71-guest-拉-image-遇到-dns-失敗try-again的排查)
- [8. 已知限制與未驗證的部分](#8-已知限制與未驗證的部分)
  - [8.3 arch 自動選擇（amd64 / arm64）](#83-arch-自動選擇amd64--arm64)

## 1. 架構

```
┌──────────────────────────────────────────────────────────────────────┐
│ Mac: arx-vm (ARX_VM_BACKEND=qemu)                                    │
│   ssh -o BatchMode=yes ardge@<host> -> sudo -n bash -s (1 per cmd)   │
│   curl <host>:59502 (init)    curl <host>:18080 (web / upgrade API)  │
└───────────────────────────────────┬──────────────────────────────────┘
                                    │
┌───────────────────────────────────┴──────────────────────────────────┐
│ KVM host <host> (an ARX device)                                      │
│   /var/lib/arx-qemu/<vm>-repo/  qemu-device.sh, installer, media     │
│   /var/lib/arx-qemu/<vm>/       console.in (FIFO) + holder, *.out    │
│   /var/lib/arx-qemu/<vm>/work/  target.img, UEFI_VARS.fd, serial log │
│   /var/lib/arx-qemu/<vm>/snapshots/<name>-<YYYYmmdd-HHMM>/           │
│   /tmp/arx-qemu-enrol/          swtpm state (tpm2-00.permall)        │
│   qemu-system-{x86_64|aarch64} -accel kvm, user net + hostfwd        │
├──────────────────────────────────────────────────────────────────────┤
│ Guest ARX OS: ttyS0|ttyAMA0 = serial, 10.0.2.2 = host loopback       │
│   :22 <- 2222   :49502 <- 59502   :80 <- 18080   :443 <- 18443       │
│   tty1..tty6 via HMP socket <vm>/monitor.sock, or VNC :5 (5905)      │
└──────────────────────────────────────────────────────────────────────┘
```

- `qemu-device.sh` 把 serial 和 QEMU monitor mux 在同一個 stdin／stdout 上（`mux=on`，Ctrl-A c
  切換），stdout 由 QEMU 的 chardev `logfile=` 寫成 `work/serial-install.log` 或
  `work/serial-boot.log`。
- stdin 接一個 FIFO（`<vm>/console.in`），由 holder 程序（`bash -c "exec 3<>FIFO; while :; do sleep
  3600; done"`）一直開著：QEMU 不會讀到 EOF，寫入端也不會卡住。所有「打字」都是寫進這個 FIFO。
- 每個需要 root 的 `arx-vm` 指令 = 一次 SSH（只用 key）＋一次 sudo，腳本經 stdin 傳過去，不留檔。
- `ARX_VM` 決定主機上的目錄：`ARX_VM=arx-qemu-test` 對到 `/var/lib/arx-qemu/arx-qemu-test`、
  `/var/lib/arx-qemu/arx-qemu-test-repo`。預設 `arx-dev` 會對到 `/var/lib/arx-qemu/arx-dev`。

## 2. 設定

| 變數 | 預設 | 用途 |
|------|------|------|
| `ARX_QEMU_HOST` | **無，必填** | KVM 主機，`<ip>` 或 `user@<ip>`（user 預設 `ardge`）。每次都要問使用者，不可自己挑 |
| `ARX_QEMU_DIR` | `/var/lib/arx-qemu/$ARX_VM` | VM 目錄；`work/`、`snapshots/` 在底下 |
| `ARX_QEMU_REPO` | `$ARX_QEMU_DIR-repo` | 主機上的 repo 子集（`hack/qemu-device.sh`、`internal/platform/defs`、`bin/arx-os-installer`、`dist/`） |
| `ARX_QEMU_MEDIA` | `$ARX_QEMU_REPO/dist/usb-flash-<platform>.img` | flasher 媒體 |
| `ARX_QEMU_TPM_DIR` | `/tmp/arx-qemu-enrol` | swtpm state（AppArmor 只允許 `/tmp`） |
| `ARX_QEMU_TPM_SOPS` | `~/ardge/arx-os-installer/secrets/qemu-enroll-tpm.permall` | 版控的 swtpm state（sops） |
| `ARX_QEMU_PLATFORM` | 依主機 `uname -m`：x86_64 → `generic-amd64`、aarch64 → `dgx-spark` | 有設就以平台決定 arch；沒設時每個指令多一次 SSH 讀 `uname -m`，見 §8.3 |
| `ARX_QEMU_ARCH` | 無 | `amd64`／`arm64`，平台名稱推不出 arch 時才需要 |
| `ARX_QEMU_VENDOR_SN` `ARX_QEMU_CHANNEL` | `ARX-QEMU-WALKER-0001` `unstable` | 這個序號在 dev 雲綁的是 unit `A26801F0100012` |
| `ARX_QEMU_MEM` `ARX_QEMU_SMP` `ARX_QEMU_TARGET_SIZE` | `32G` `16` `1T` | 目標碟是稀疏檔（production layout）。**至少 1 TB（十進位 1e12）**：1.1.0 起 manager 在 VM 上要求最大那顆碟 ≥ 1 TB、不能 override，不足時 `init deploy` 回 412 `VM_RESOURCE_INSUFFICIENT`（disk below the minimum）。`qemu-device.sh` 會沿用既有的 `work/target.img`，改大小要先刪它（`--fresh` 會連 UEFI vars 一起重建，不要用） |
| `ARX_QEMU_PORT_SSH/_MANAGER/_HTTP/_HTTPS/_JOB` | 2222／59502／18080／18443／18999 | 主機上的轉發 port；JOB 只綁 127.0.0.1 |
| `ARX_QEMU_VNC` | `5`（5905） | 設成空字串就不開 VNC |
| `ARX_QEMU_STATE` | `~/.cache/arx-vm-qemu` | Mac 上的「只試一次」標記、web cookie jar（`<host>/<vm>/`） |
| `ARX_QEMU_READY_TIMEOUT` | `1800` | `restore`／`wait-ready` 等 core 與 cluster Ready 的秒數 |
| `ARX_QEMU_SUDO_PW` | 未設定 = 主機是 NOPASSWD sudo | 主機 sudo 密碼 |
| `ARX_VM_OWNER_PW` | — | guest 的 owner 密碼：`init deploy`、serial 登入、`web-login` 用 |
| `ARX_VM_OWNER` | `ardge` | guest 的 owner 帳號（`guest-ssh-key`、`guest-ssh`） |

密碼只在執行時從使用者給的來源或 sops 放進環境變數，不寫進檔案、不放在命令列、不印出來。
TPM state 每次都從 sops 解密後經 stdin 傳到主機，不落地在 Mac。

## 3. 指令對照

| 指令 | QEMU 上做的事 | 狀態 |
|------|---------------|------|
| `install --manifest <ver> [--force] [--installer-version <v>]` | 停用中的 swtpm（沒有 QEMU 掛著才停）→ TPM state 跟 sops 比 sha，不同就備份後還原 → FIFO＋holder → `qemu-device.sh install`（明確的 `--hostfwd`）→ 等 root prompt → `arx-os-installer flash --manifest <ver> --yes [--force]` → 檢查 `Opening manifest arx_<ver>.bin` 與 `__RC_FLASH=0__` → `poweroff -f` | 流程照實跑的腳本改寫 |
| `start` | boot 階段：檢查 target／UEFI vars／TPM state 存在、port 沒被占用 → `qemu-device.sh boot`，轉發 2222／59502／18080／18443、VNC :5 | 同上 |
| `stop` | 經 serial mux 的 monitor 送 `system_powerdown`（ACPI），等最多 5 分鐘 | **未實測** |
| `stop --kill` | `pkill` 我們這台的 QEMU，等它和 swtpm 都退出 | 實跑過 |
| `status` | `running`／`stopped`（不用 sudo） | 實跑過 |
| `info` | 程序、port、目前階段、TPM sha、work dir、媒體 | 實跑過 |
| `ip` | 第一行是主機位址，之後是各轉發 port（`arx-vm ip \| head -1` 取位址） | — |
| `tpm-check` | 主機上的 state sha vs sops 那份 | — |
| `tpm-restore --yes` | VM 停著時：備份現有 state（`.bak-<時間>`）後換成 sops 那份 | 同 install 內的還原 |
| `tpm-backup <dir>` | VM 停著時把主機上的 state 複製到 Mac 的 `<dir>`（600），核對 sha | — |
| `line` `type` `key` | 寫進 serial FIFO（VM 沒在跑就拒絕，避免輸入留到下一次開機） | 實跑過 |
| `cap <file.txt\|->` | serial log 最後 `ARX_QEMU_CAP_BYTES`（6000）位元組，去掉 ANSI；不是截圖 | 實跑過 |
| `run-job [<script> [wait]]` | serial 登入一次（需要時）＋`sudo -i`，腳本經主機 loopback HTTP 傳進 guest、核對 sha256，輸出用唯一標記包起來讀回 | 實跑過 |
| `init status\|progress\|deploy --yes` | guest manager API；deploy 一律帶 registry proxy | 實跑過 |
| `wait-ready` | 等 core（`auth/verify` 連續 3 次 400），再等 manager `cluster/status` 的 `state=Ready` 且 `webEntry.ready=true` | **未實測** |
| `snapshot <name> [desc] [--state "<…>"]` | 見 [§5](#5-snapshot-與-restore) | 流程實跑過，`arx-vm` 版本只做過模擬 |
| `snapshots` | 列出 `snapshots/` 下的快照：`[*]<id>␉name␉created␉大小␉state␉desc`（`*` = 最後拍或還原的那份） | 只做過模擬 |
| `restore <id\|name> [--no-wait]` | 見 [§5.2](#52-restore未實測) | **未實測** |
| `snapshot-delete <id\|name>` | 刪掉那個快照目錄（不可復原） | 只做過模擬 |
| `checkpoint [<snapshot>] [--user <name>]` | restore 後的檢查點，見 [§5.3](#53-restore-後的檢查點未實測) | **未實測** |
| `upgrade-watch` `check …` | 試升驗證 job，見 [§6](#6-試升驗證-job) | 腳本實跑過，參數化後只做過模擬 |
| `web-login` | 以 owner 走一次 web OAuth 登入，cookie jar 存在 Mac（600）；失敗留標記、不重試 | 流程實跑過 |
| `test-user create <name> --yes` `test-user get <name>` | 經 web API 建立／查詢測試使用者（見 [§6.2](#62-測試使用者)） | 流程實跑過 |
| `fail2ban get` `fail2ban off --yes` | `GET`／`PUT /api/v1/security/protection`（owner cookie），off 後讀回確認 | API 實測過；`arx-vm` 指令只做過語法檢查 |
| `guest-ssh-key [<pub>]` | 經 serial 以 root 把 Mac 的公鑰加進 VM owner 的 `authorized_keys`，再 `systemctl enable --now ssh.service` | 步驟手動實測過；`arx-vm` 版本只做過模擬 |
| `guest-ssh <cmd…>` | 只用 key（BatchMode、publickey）SSH 進 VM 的 owner 帳號（主機的 2222） | 同上 |
| `guest-sudo-nopasswd --yes` | **選項，待使用者決定**：VM 內 `/etc/sudoers.d/99-<owner>-nopasswd` | **未實測** |
| `purge-media --yes` | 刪主機上的 flasher 媒體（含 line credentials） | — |
| `add-nvme [sizeMB]` `del-nvme` | VM 開機中熱插／拔一顆稀疏 NVMe（預設 20480 MB，guest 看到 `nvme1n1`），見 [§8.2](#82-第二顆碟熱插拔add-nvmedel-nvme) | 用同等腳本實測過；`arx-vm` 指令本身未實測 |
| `bootorder` `net-shared` `memsize` | 不適用，exit 3 並說明替代做法 | — |

「流程照實跑的腳本改寫」的意思是：步驟與檢查跟實機上手動跑過的腳本相同，但 `arx-vm` 版本本身
只做過語法檢查與本機容器內的模擬（假的 ssh／QEMU／swtpm／installer），還沒有對真的主機跑過。

## 4. 端到端流程

以下是實機上的實際順序；括號內是對應的 `arx-vm` 指令。

### 4.1 主機

1. 問使用者用哪台，先唯讀探測（[qemu-host.md](qemu-host.md#1-probe-first-read-only-before-anything-else)）。
   x86 實驗主機的典型結果：48 執行緒、可用記憶體 100 GB 以上、`/var` 數百 GB 可用、
   2222／59502／18080／18443／5905 沒被占用、有 `/dev/kvm`、dev 雲回 200。
2. 安裝套件（裝在 overlay，**主機重開機就消失**）：x86 `qemu-system-x86 qemu-system-data qemu-utils ovmf
   swtpm swtpm-tools exfatprogs gdisk`；aarch64 見 [qemu-host.md](qemu-host.md#2-prepare-only-after-the-user-agrees)。
3. 建 `/var/lib/arx-qemu/<vm>`（root，700）。`/var/lib/arx-qemu` 裡原本就有別人的檔案，不要碰。

### 4.2 flasher 媒體

1. 在 Mac 的 arx-os-installer devcontainer 裡，從要測的 OS 版本 tag 開 worktree（例：
   `.worktrees/usb-v<os ver>`，tag `v<os ver>`），跑
   `make build && make rootfs-arx-flasher ARCH=amd64 && make usb-image-generic-amd64`。
   `rootfs-arx-flasher` 需要 `ARX_LINE_CLIENT_SECRET_{UNSTABLE,TESTING,STABLE}`：從 ardge-infra 的
   sops 經 stdin／環境變數傳入，不寫進 argv 或檔案。build log 會有
   `line credentials written: unstable testing stable`。**這個媒體帶著 line credentials。**
2. 交叉編譯同版本的 installer（`bin/arx-os-installer`，amd64）。
3. 傳到 `/var/lib/arx-qemu/<vm>-repo/`：`hack/qemu-device.sh`、`internal/platform/defs`、
   `bin/arx-os-installer`、`dist/usb-flash-generic-amd64.img`。媒體用 zstd 串流（約 4.3 GB，
   主機上約 30 秒）；兩端核對 sha256；刪掉 macOS tar 帶來的 `._*`。ARX 主機沒有 rsync。
   Mac 經 VPN 到 192.168.6.x 只有約 2 MB/s 時，不要傳 OS bundle：`flash` 讓 guest 自己下載。

### 4.3 TPM 身分（`tpm-check`、`tpm-restore`）

- swtpm state 在 `/tmp/arx-qemu-enrol/tpm2-00.permall`（600），來源是 sops 的
  `secrets/qemu-enroll-tpm.permall`。EK 在這份 state 裡，`ARX_QEMU_VENDOR_SN` 的序號綁的就是這個 EK；
  換 EK 會讓 enroll 回 409。
- **swtpm 停止時會把 state 寫回檔案**（`qemu-device.sh` 的 `trap stop_swtpm EXIT`），所以每跑一次
  sha 都會變，EK 不變。sha 只能拿來判斷「從上次停下後有沒有被開過」，不能當成 EK 變了。
- 每次 install 前都比對 sops 那份；不同就先備份成 `.bak-<時間>` 再還原（`install` 會自動做，
  也可以單獨跑 `tpm-restore --yes`）。
- 只停 cmdline 指向我們 state 目錄、而且沒有 QEMU 掛著的 swtpm。
- `/tmp` 在主機重開機後會清空：`start` 找不到 state 會拒絕（swtpm 會默默產生新的 EK），先 `tpm-restore --yes`。
- 同一份 state **不可以同時在兩個地方跑**（devcontainer、其他主機）。
- **不要跑 `qemu-device.sh clean`**：它會 `rm -rf` TPM 目錄。

### 4.4 install＋flash（`install --manifest <ver> [--force]`）

1. 停掉舊 VM 後，**等到我們的 QEMU 完全退出**才做下一個檢查：`pkill` 之後 QEMU 不會立刻退出，
   太早檢查「有沒有 qemu」會中止（不會動到 TPM 和磁碟）。
2. install 階段要明確給 `--hostfwd tcp::2222-:22 --hostfwd tcp::59502-:49502`：沒給時
   `qemu-device.sh` 套用預設的 `tcp::49502-:49502`，而主機自己的 manager 占著 49502，QEMU 起不來
   （`Could not set up host forwarding rule 'tcp::49502-:49502'`）。
3. QEMU 的 chardev logfile 開檔時會清空，所以新階段的 serial 輸出從第 1 個位元組開始讀。
4. flasher 會自動以 root 登入。**看到 root prompt 之前不要打字**：在 GRUB 按鍵會停住或編輯選單。
5. `arx-os-installer --version` 確認版本（`--installer-version` 可強制比對），然後
   `flash --target /dev/nvme0n1 --skip-slot-check --channel unstable --manifest <ver> --yes`。
   `--manifest` 把平台版本鎖住，不受 channel 上何時出新版影響；OS 用 manifest 指定的版本。
6. 目標碟已經有安裝時，非互動模式要加 `--force`（否則 `target /dev/nvme0n1 already contains data;
   pass --force`，磁碟不會被動到）。
7. 檢查 log 有 `Opening manifest arx_<ver>.bin`，否則中止；成功時會看到
   `Enrolled as <unit>`、`__RC_FLASH=0__`。之後 `sync; poweroff -f`。
8. 實測時間：flash 約 1～2 分鐘（KVM，guest 自己下載 bundle）。

### 4.5 開機（`start`）

boot 階段沿用同一個 `UEFI_VARS.fd`（flash 寫入的開機項目在裡面）。轉發 2222→22、59502→49502、
18080→80、18443→443，`--vnc 0.0.0.0:5`。約 1 分鐘後 `GET :59502/api/v1/cluster/status` 回 200
（hostname `generic-amd64-<…>`、網卡 `enp0s3`）。

### 4.6 新 VM 的初始化流程（整體**未實測**，下一輪新 VM 開始採用）

```
install → start → snapshot 1 (<ver>-flashed) → 開 pre-init SSH → init deploy (registry proxy)
  → 確認 registries.yaml → guest-ssh-key → web-login → fail2ban off → 讀回確認
  → snapshot 2 (<ver>-initialized, SSH on, Fail2Ban off)
```

1. `install --manifest <ver>`、`start`，cluster/status 回 200（未初始化）。
2. **snapshot 1**：`arx-vm snapshot <ver>-flashed "uninitialized" --state "init=no ssh=off fail2ban=n/a registry-proxy=n/a"`
   → `<ver>-flashed-<YYYYmmdd-HHMM>`。未初始化時 serial 沒有 owner 帳號可登入，`snapshot` 需要 root
   shell 才能關機：此時 VM 先 `stop`（ACPI，經 monitor 送 `system_powerdown`，用同等腳本實測過，約 1 分鐘）
   或 `stop --kill` 再拍（VM 停著時 `snapshot` 直接複製，不會重開）。
3. **開 pre-init SSH**：照 arx-ctl-console 的「Recipe: enable pre-init SSH」（arx-console 選單
   「Enable / Disable SSH Access」）。QEMU 上 arx-console 在 tty1：用 `screen <png>` 看畫面，用
   `tty-key down down`、`tty-key ret`、`tty-key spc`、`tty-key esc` 操作（§8.1；sendkey 和 screendump 實測可用，
   但**這個 recipe 在 pre-init VM 上還沒走過**）。`arx-vm key` 送的是 serial，到不了 tty1。pre-init 的帳密是
   `admin`／裝置序號，**每組帳密只試一次**。
4. **初始化**：`init deploy --yes`，`registryMirrors` 一律把 docker.io、gcr.io、ghcr.io、nvcr.io、
   quay.io、registry.k8s.io 指到 `https://proxy.ardge.me`。進度用 `init progress`，guest 內的狀態
   **優先走 SSH 看，serial 是備援**。進入 `Ready` 後確認 `/etc/rancher/k3s/registries.yaml` 存在且
   mirror 指向 proxy.ardge.me（`check db` 的 R 段或 `guest-ssh cat …`）。實測約 25 分鐘。
   1.1.0 起 target 小於 1 TB（十進位）時 deploy 回 412 `VM_RESOURCE_INSUFFICIENT`，裝置不會被動到：
   刪掉 `work/target.img`、以預設 `1T` 重跑 `install --force`（會再 enroll 一次，同 SN／EK），並刪 Mac 上的
   `~/.cache/arx-vm-qemu/<host>/<vm>/init-deployed` 標記（2026-11-18 在 600G 的 VM 上實測）。
5. **SSH 認證（初始化後，實測）**：`guest-ssh-key` 經 serial root shell 把 Mac 的公鑰放進 VM owner 的
   `~/.ssh/authorized_keys`（owner 的 home 是 `/home/<owner>`，在 `/var` 的 ext4 上；`.ssh` 700、
   檔案 600、owner 擁有），再 `systemctl enable --now ssh.service`（初始化後預設是 disabled；enable
   會建立 `sshd.service` alias）。**只放在 VM，不放在 QEMU 主機上**。實測：sshd 是
   `PasswordAuthentication yes`、`PubkeyAuthentication yes`、`UsePAM yes`、
   `PermitRootLogin without-password`；nft 沒有擋 22 的規則；QEMU 的 hostfwd 2222→22 就夠，
   `ssh -p 2222 -o PreferredAuthentications=publickey <owner>@<host>`（= `guest-ssh`）可以登入。
   key 登入不經過 arx-pam-oauth，所以不會被 Fail2Ban 計數；密碼登入只當備援，每組帳密只試一次。
   VM 關機再開機後 SSH 仍是 enabled、key 登入照常可用（實測）：`ssh.service` 的 enable 存在
   `/etc`（overlay 的 upper layer 在 ext4 的 etc-data），`/home` 在 `/var` 的 ext4。
6. **NOPASSWD sudo（選項，待使用者決定，預設不做）**：`guest-sudo-nopasswd --yes` 在 VM 內寫
   `/etc/sudoers.d/99-<owner>-nopasswd`（visudo 檢查過才放）。沒有它時 `sudo -n` 要密碼（實測），
   SSH 只跑非 root 的檢查；需要 root 的檢查（用 `/etc/rancher/k3s/k3s.yaml` 的 kubectl、經
   `kubectl exec` 的 psql、journal）仍走 serial（`run-job`、`check …`）。
7. **關 Fail2Ban（實測）**：`web-login` 後 `fail2ban off --yes`，即 `PUT /api/v1/security/protection`
   body `{"enabled":false}`（owner 的 web cookie），回 200；`fail2ban get` 讀回 `enabled=false`，
   `maxAttempts`／`windowSeconds`／`banSeconds` 保持原值。預設值：
   `enabled=true maxAttempts=10 windowSeconds=300 banSeconds=86400`。
   1.1.0 起 API 拒絕沒有同源標頭、用 cookie 認證的寫入（POST/PUT/PATCH/DELETE）：回 403
   `cross-origin request refused`（arx-platform-api `internal/middleware/cross_origin.go`）。`arx-vm` 的
   cookie 寫入（`fail2ban off`、`test-user create`）一律帶 `Sec-Fetch-Site: same-origin`；手動用 curl
   打寫入 API（例如 §4.8 的升級上傳）也要帶這個標頭（2026-11-18 在 1.1.0 VM 上踩到）。
8. **snapshot 2**：`arx-vm snapshot <ver>-initialized "SSH on, Fail2Ban off, registry proxy" --state "init=yes ssh=on fail2ban=off registry-proxy=on"`
   → `<ver>-initialized-<YYYYmmdd-HHMM>`。

下一輪要實測確認的項目：

- pre-init SSH 實際用哪個帳號、哪種認證（arx-ctl-console 寫的是 `admin`／裝置序號；每組帳密只試一次）。
- 在 pre-init 開的 SSH，初始化之後是否仍然開著（初始化後 `ssh.service` 預設是 disabled，見第 5 步）。
- 初始化是否會重設 port 22 的 nft 規則（初始化後實測沒有擋 22 的規則；pre-init 開的設定是否被蓋掉未知）。
- 經 API 關 Fail2Ban 之後，SSH 密碼錯誤是否真的不再封鎖（API 讀回 `enabled=false` 已實測）。
- authorized_keys 與 `ssh.service` 在**升級**後是否保留（關機再開機後保留已實測）。

已實測、不用再驗：serial 登入**不受 Fail2Ban 管**——PAM log 的 `rhost=` 是空的、audit `addr=?`；
serial 登入失敗一次後 `ip_failure_events` 與 `banned_ips` 都還是 0，沒有 `/var/lib/arx/fail2ban.json`，
nft 的 denied set 是空的。

### 4.7 進 guest：serial console（`run-job`、`line`、`cap`）

- 沒有綁 developer cloud 帳號時，API 無法開 SSH：`GET /api/v1/system/services/ssh` 回 403
  `DEVELOPER_ACCOUNT_REQUIRED`，sshd 在 kex 階段就 reset。這種 VM 的 guest 內工作都走 ttyS0
  （新流程改在 pre-init 階段從 arx-console 開 SSH，見 §4.6）。
- OS 登入（PAM）透過 core 的 `/api/v1/auth/verify` 驗密碼。剛重開機時 core 還沒起來，登入會失敗
  （`authentication webhook unavailable` → `Login incorrect`）。
- **登入前的守門（實測）**：只看 `auth/verify` 不夠。arx-pam-oauth 要等 oauth2 pod Ready 才會成功，
  而 core 的 `/auth/verify` 更早就回 400。失敗的那次 log 只有 `pam_unix(login:auth): authentication
  failure`、沒有 arx-pam-oauth 成功的紀錄，oauth2 pod 約 30 秒後才啟動完成。oauth2 還沒起來時各端點的回應：

  | 端點 | oauth2 未起來 | oauth2 起來後 |
  |------|---------------|---------------|
  | `POST /api/v1/auth/verify` | 400 | 400 |
  | `GET /api/v1/account/users`（不帶 cookie） | 401 | 401 |
  | `GET /api/v1/account/users`（帶 cookie） | 503 `oauth2 server unavailable` | 200 |
  | `GET /oauth2/login` | 502 | 200 |

  所以只有 `/oauth2/login` 分得出來。但實測發現，`/oauth2/login` 剛轉成 200 之後的幾十秒內，PAM（arx-pam-oauth）
  仍可能失敗：journal 裡只有 `pam_unix … authentication failure`，看不到 arx-pam-oauth 的紀錄；同一時間，帶 cookie 打
  API 會回 502 `failed to verify session`。這段時間內登入就會失敗；等 oauth2 持續 200 約 4 分鐘後再登入，就成功了。
  因此 `run-job` 送密碼前要求：
  1. `GET 127.0.0.1:18080/oauth2/login` **連續 2 分鐘**都回 200（每 10 秒檢查一次，只要有一次不是 200 就中止）；
  2. `POST 127.0.0.1:18080/api/v1/auth/verify` 連續 3 次回 400。
  如果 Mac 有 web session，也可以多檢查一項：帶 cookie 打 users API 不能是 5xx 或 502。
  `web-login` 也用同樣的守門（從 Mac 打 `<host>:18080`）。
- **每組帳密只試一次**：`run-job` 登入或 `sudo -i` 失敗時在 Mac 留標記，之後拒絕再試，
  直到人工確認後刪掉標記。console 停在 `Password:` 時不送任何東西。
- serial 貼長一點的輸入會掉字（第一次就 BADSUM）。所以 job 放在主機 loopback 的短命 HTTP server
  （`127.0.0.1:18999`），guest 用 `10.0.2.2:18999` 下載，核對 sha256 前 16 碼後才執行；輸出寫到
  `/root/job.out`，用 `__J<時間>_BEGIN__`／`_END__` 標記包起來從 serial log 讀回。
- 開好的 root shell 會一直留著（`dmesg -n 1; stty -echo; PS1="# "`），之後的 `run-job` 直接用。
- 只看畫面用 `cap -`（唯讀，不送任何輸入）。

### 4.8 試升

1. 升級前：先 `snapshot`（[§5](#5-snapshot-與-restore)），再 `check baseline` 收基準。
2. 需要保留中途資料時，`upgrade-watch start --tag <t>` 在 guest 裡起背景記錄器（[§6](#6-試升驗證-job)）。
3. 從 Mac 對 `<host>:18080` 走 web 的 OAuth 登入一次（`web-login`），
   `POST /api/v1/maintenance/firmware-upgrade/upload` 上傳 `.bin`（只有 unstable channel 的裝置接受
   本機建的 `.bin`）；之後用 `GET /api/v1/maintenance/upgrade-status` 看進度。中途 web 回 503／500
   是正常的，升級進行中不要登入 serial。一次升級實測約 15～20 分鐘。
4. 升級過程中 VM 會重開機一次（firmware 步驟），新的 core 套用 k3s config 時 k3s 會再重啟一次（實測）。
   VM 裡起的東西（例如 `upgrade-watch` 的記錄器）在重開機時就停了：等登入守門通過後再
   `upgrade-watch start --tag <同一個 tag>` 接著記（log 是附加的）。
5. 完成、core 回來之後：`upgrade-watch summary`、`check baseline|flux|pulls|db|otel`。

### 4.9 拆除與清理

1. `stop`（或 `stop --kill`），確認 QEMU、swtpm 都已退出；`info` 看剩下什麼。
2. `purge-media --yes`：刪 `<vm>-repo/dist/usb-flash-*.img` 和 `work/media.img`（**含 line credentials**）。
3. FIFO holder 會留著（無害）；整台不要了再 `pkill -f '3<>/var/lib/arx-qemu/<vm>/console.in'`，
   刪 `/var/lib/arx-qemu/<vm>` 與 `<vm>-repo`（快照也在裡面）。TPM state 與 `.bak-*` 留著或確認
   sops 那份還在再刪。
4. Mac 上：刪 worktree 裡的 `dist/*.img` 與 devcontainer 的 `/var/tmp/arx-os-installer/rootfs-arx-flasher-amd64`
   （也有 credentials）、`git worktree remove --force .worktrees/usb-<tag>`、關掉 devcontainer、
   刪 `~/.cache/arx-vm-qemu/<host>/<vm>/web.jar`。
5. 主機上的 QEMU 套件在 overlay，主機下次重開機就會消失；不需要時不用另外 purge。
6. 在 dev 雲註冊過的 unit 是固定身分，不用刪。

## 5. Snapshot 與 restore

`qemu-device.sh` 沒有 live snapshot（target 是 raw 稀疏檔），所以快照是**關機後的檔案複製**，
放在 `/var/lib/arx-qemu/<vm>/snapshots/<name>-<YYYYmmdd-HHMM>/`。`<name>` 是 `<version>-<state>`，
例如 `<ver>-flashed`、`<ver>-initialized`（目錄是 `<ver>-initialized-<YYYYmmdd-HHMM>`）；同名可以有多份（時間不同），用 name 指定時必須唯一。

一份快照的內容：

| 檔案 | 說明 |
|------|------|
| `target.img` | reflink（檔案系統支援時）或 `cp --sparse=always` 的稀疏複本 |
| `UEFI_VARS.fd` | **開機項目在這裡**，少了它 target 開不起來 |
| `platform` | `work/platform`（有的話） |
| `tpm2-00.permall` | swtpm state（同一個 EK） |
| `serial-boot.before-snapshot.log` | 開機階段一啟動就會清空 serial log，先留一份 |
| `qemu-img-info.txt` | `qemu-img info` |
| `meta.txt` | `name` `desc` `state` `created` `vm_was` `poweroff_seconds` `copy_seconds` `copy_method` `tpm_sha` `uefi_sha`（sha256 前 16 碼）`target_bytes` `target_alloc` `src_alloc` `guest_version` `guest_registries_sha` `qemu_cmdline` `boot`（qemu-device.sh 的開機參數） |

### 5.1 snapshot（流程實跑過）

`arx-vm snapshot <ver>-<state> [desc] [--state "ssh=on fail2ban=off registry-proxy=on"]`

1. 空間檢查：`need = target.img 實際配置 + 10G`，可用空間 < `2 × need` 就拒絕。
2. VM 在跑時：serial 最後一行必須是 root prompt（只讀 log，不送任何東西），否則拒絕並提示先
   `run-job`。先經 serial 讀 guest 的 `VERSION` 與 `registries.yaml` 的 sha（給檢查點用；讀不到就記
   `unknown`），再經 QEMU monitor 送 `system_powerdown`（ACPI，實測約 1 分鐘乾淨關機），等 QEMU
   退出（最多 5 分鐘）、swtpm 退出。
   **snapshot 絕不 kill VM**：5 分鐘內沒關就中止，什麼都不複製。
3. 複製：先試 `cp --reflink=always`，不支援就 `cp --sparse=always`；再複製 UEFI vars、platform、
   TPM state、serial log。
4. 驗證：TPM／UEFI／platform 逐位元組比對，target.img 比對大小（不比內容，避免讀兩次整顆碟）。
   失敗就刪掉這份快照，VM 原本在跑就照原樣重開，然後中止。
5. 寫 `meta.txt`、`qemu-img info`，把這份記成目前快照（`snapshots/CURRENT`）。
6. VM 原本在跑就用**同一組開機參數**重開（跟 `start` 共用）。VM 原本是停的就不開。

x86 實驗主機實測（ext4，**不支援 reflink**；`target.img` 600G 稀疏、實際配置約 29G）：關機 61 秒，
稀疏複製 11 秒，含重開機啟動總共約 2 分鐘。`cp --reflink=auto --sparse=always` 在 ext4 上等同稀疏複製。

### 5.2 restore（流程已用同等腳本實測，`arx-vm restore` 指令本身未實測；見 §5.4）

`arx-vm restore <id|name> [--no-wait]`（會丟掉目前狀態：呼叫的 skill 要先跟使用者確認）

1. 驗證快照：`tpm2-00.permall`、`UEFI_VARS.fd` 的 sha 要跟 meta 一致，`target.img` 大小跟 meta 一致；
   可用空間至少 `快照的 target.img 配置 + 10G`。
2. 停 VM：先經 monitor 送 `system_powerdown`（ACPI，實測約 1 分鐘乾淨關機；不會往 serial login 提示打字），
   逾時才 kill（restore 允許強制停止）；等 swtpm 退出。
3. 先把 target 複製成 `target.img.restore` 再 `mv` 蓋過（複製失敗時原本的 target 不動）；再複製
   UEFI vars、platform；目前的 TPM state 先備份成 `.bak-<時間>`，再換成快照那份。
4. 核對還原後的 TPM／UEFI sha，記成目前快照，用目前設定的開機參數開機（跟快照記錄的不同時警告）。
5. 沒加 `--no-wait` 就等 Ready：core `POST /api/v1/auth/verify` 連續 3 次回 400 →
   manager `GET :59502/api/v1/cluster/status` 的 `data.state=Ready` 且 `data.webEntry.ready=true`
   （`ARX_QEMU_READY_TIMEOUT`，預設 1800 秒）。HelmRelease／Kustomization 的 Ready 由檢查點確認。

### 5.3 restore 後的檢查點（**未實測**）

`arx-vm checkpoint [<snapshot>] [--user <name>]`（不給 snapshot 就用 `CURRENT`）：

| 項目 | 怎麼查 | 比對 |
|------|--------|------|
| 版本 | guest `/etc/arx-release` 的 `VERSION`；API `GET /api/v1/system/info`（有 web session 時） | 跟 meta 的 `guest_version` |
| HR／KS | `kubectl get hr,ks -A` | 全部 `Ready=True` |
| registries.yaml | `/etc/rancher/k3s/registries.yaml` 的 sha256 前 16 碼 | 存在，且跟 meta 的 `guest_registries_sha` 相同 |
| 測試使用者 | `arx_db` 中有 `username` 欄位的表；API `test-user get <name>` | 那一列還在 |
| CNPG | `clusters.postgresql.cnpg.io` | `Cluster in healthy state`，ready = instances |

guest 端每項印一行 `PASS`／`FAIL`／`SKIP`，最後 `CHECKPOINT PASS|FAIL`。

### 5.4 實測紀錄

下面是在 x86 實驗主機上，用手寫的同等腳本實際跑出來的結果，步驟跟本頁相同。**`arx-vm restore` 和 `checkpoint` 這兩個指令本身還沒在實機跑過。**

- **停機**：
  - 透過 serial mux 切到 QEMU monitor，送 `system_powerdown`（ACPI）。guest 約 1 分鐘就乾淨關機（實測 56 秒），QEMU 和 swtpm 都會自己退出，不用 kill。
  - 這個方法不管 serial 停在哪裡都能用，login 提示或 root shell 都可以。改用 serial 打 `systemctl poweroff` 的話，serial 必須已經在 root shell，否則那串字會被當成登入帳號送出去。
- **複製**：target 實際配置約 30G 的稀疏 `target.img`，複製回去約 20 秒。再換回 UEFI vars、platform 和 TPM state，TPM sha 跟 meta 一致。
- **開機到可用**：開機後約 2.5 分鐘 core `auth/verify` 回 400，約 2.7 分鐘 `/oauth2/login` 回 200。到這時 HelmRelease 和 Kustomization 全部 Ready，CNPG 也 healthy。
- **TPM／enroll**：還原後不用重新 enroll。web 登入、升級上傳（簽章驗證）都正常。
- **還原後的檢查**：版本、HR／KS、CNPG、測試使用者那一列，都跟拍快照時一致。這是用 serial job 逐項確認的，`checkpoint` 指令本身還沒跑過。
- **跟升級測試有關的注意事項**：
  - **OS 升級切換 slot 之後，guest 的 `/root` 會被清空。** `/root` 在 overlay 上，換 slot 時內容不會保留。升級測試的背景紀錄和證據要寫到 `/var`（例如 `/var/tmp`），那裡是 ext4，會保留。
  - **pg_dump 每次都會輸出 `\restrict <隨機 token>` 和 `\unrestrict <token>` 這兩行**，所以直接拿 `pg_dump | sha256sum` 比對，每次結果都不同。比對前要先 `grep -vE '^\\(un)?restrict '`；PG18 另外還要去掉 `transaction_timeout` 那一行。

## 6. 試升驗證 job

`scripts/jobs/*.sh` 是在 guest 內以 root 執行的腳本，`arx-vm` 把參數以 `NAME=value` 行加在前面，
經 `run-job` 送進去（serial，見 §4.7）。除了 `upgrade-watch`（記錄器與 log 寫在 `/var/tmp`；`/root` 會在升級切 slot 時被清掉）、
`guest-ssh-key`、`guest-sudo-nopasswd` 之外都是唯讀。

| 指令 | job | 內容 |
|------|-----|------|
| `upgrade-watch start [--tag <t>] [--minutes 90] [--interval 5]` | `upgrade-watch.sh` | 背景記錄器：每 interval 秒記 Jobs、flux-system／system-upgrade pod、SUC plan、arx-flux helm release secret、未 Ready 的 HR、CNPG cluster／pod、core／manager pod，寫到 `/var/tmp/arx-watch-<tag>.log`（升級後被刪掉的 hook Job 也留得住） |
| `upgrade-watch summary [--tag <t>]` | 同上 | 每個不同的行第一次與最後一次出現的時間 |
| `upgrade-watch stop [--tag <t>]` | 同上 | 停掉記錄器 |
| `check baseline [--since <RFC3339>] [--want-migrations "<v…>"] [--loki <regex>]` | `check-baseline.sh` | 版本、arx-metadata／upgrade-state、HR／KS／pod、image、k3s config 與重啟、core 的 recovery／migration log、atlas revision（給 `--want-migrations` 才比對）、image revision、registries.yaml；`--loki` 另查 Loki |
| `check flux [--since <t>]` | `check-flux.sh` | Flux controller、arx-flux release、KS／HR、SUC plan 與 busybox、Flux image pull、otel、HR timeout、registry mirror |
| `check pulls` | `check-pulls.sh` | kubelet `Pulled` event（含耗時；event 約一小時後消失，要盡早跑）、containerd 連過的 registry host |
| `check db [--user <name>]` | `check-db.sh` | registries.yaml（遮掉帳密）、CNPG、`arx_db` 每張表的筆數、測試使用者的列（遮掉密碼欄位） |
| `check otel` | `check-otel.sh` | otel collector 的 init container（queue purge）、Error pod 的結束原因 |
| `check checkpoint [--user <name>]` | `check-checkpoint.sh` | §5.3 的 guest 端（不跟快照比對時只檢查存在與 Ready） |

所有 `check` 都可加 `--wait <秒>`（預設 600）。記錄器活不過 VM 重開機（升級的 firmware 步驟會重開一次），
重開後要再 `start` 一次；同一個 tag 的 log 是附加的，`summary` 會看到中間的空檔。這些 job 需要 root
（k3s.yaml、`kubectl exec` psql、journal），所以走 serial；選了 NOPASSWD 選項之後才能改走 SSH。

### 6.1 web session

`web-login` 以 owner 走一次 OAuth（`/oauth2/login` → authorize → callback），密碼經 stdin 給 curl，
不進 argv。cookie jar 在 `~/.cache/arx-vm-qemu/<host>/<vm>/web.jar`（600）。失敗會在同目錄的
`web-login.log` 留 `FAILED`，之後拒絕再試。token 過期（API 回 401）時，等 web 回 200 一陣子後再登入一次。

### 6.2 測試使用者

`test-user create <name> --yes`（例：`upgrade-check`）經 `POST /api/v1/account/users` 建立，用來確認
資料在升級／還原後還在：

- `roleID` 必填：從 `GET /api/v1/account/roles?pageSize=1000` 找名稱為 `member` 的角色（必須剛好一個）。
- 密碼隨機產生，base64 編碼後送出（API 要求至少含字母、數字、符號各一）；**不印、不存**。
- 每個名稱只送一次（Mac 上的標記）；`test-user get <name>` 查 API，`check db --user <name>` 查 DB。

## 7. 主機守則

- 主機是別人的工作機：不碰別人的檔案（`/var/lib/arx-qemu` 裡的 `qemu.test`、`serial/`、`tmp/`、
  `test-production.log`）、主機的 k3s、PVC；**絕不重開主機**。
- 主機的 sudo 也走它自己的 core webhook：`arx-vm` 送密碼前先確認主機 `auth/verify` 連續 3 次回 400；
  sudo 被拒時留標記、不重試。指令之間留點間隔，不要迴圈呼叫 `line`／`key`（每次都是一次 sudo），
  要做多件事就寫成一個 `run-job`。
- 任何時候只停「我們的」程序：cmdline 指向 `<vm>/work/` 的 QEMU、指向我們 TPM 目錄的 swtpm。
- 有別的 QEMU 掛著同一份 TPM state 時一律中止。
- 快照很大（每份約等於 target 的實際配置）：拍之前看空間，不要的用 `snapshot-delete` 刪。
- SSH 公鑰只放進 VM 的 owner，**不放在 KVM 主機上**（主機的 key 是另一件事，見 qemu-host.md）。
- **主機重開後**（主機的 `/` 是 overlayroot）：apt 裝的 QEMU、swtpm、OVMF 會消失，`/tmp` 裡的 TPM 目錄也會不見；
  `/var/lib/arx-qemu`（work、snapshots）會留下來。開 VM 之前先唯讀確認 `command -v qemu-system-x86_64 swtpm`（aarch64：`qemu-system-aarch64`）、
  `OVMF_CODE_4M.fd`（aarch64：`/usr/share/AAVMF/AAVMF_CODE.no-secboot.fd`）、TPM 目錄是否存在，以及快照的 tpm sha 是否與 meta 相符。缺少的話，照
  [qemu-host.md](qemu-host.md) 重裝同一組套件，`mkdir -m 700` TPM 目錄，再用 `restore` 還原（restore 會把快照的
  TPM state 複製回去，並核對 sha）。
- 主機的 resolver 設定不能動（不改 resolved、不裝 DNS 服務）；guest 的 DNS、hosts 也不改，以免測試條件和真機不一樣。

### 7.1 guest 拉 image 遇到 DNS 失敗（`lookup …: Try again`）的排查

guest 的 DNS 是 slirp 的 `10.0.2.3`，slirp 會轉給主機的 `/etc/resolv.conf`（systemd-resolved stub
`127.0.0.53`），再由 resolved 往 DHCP 給的上游查。實測時，問題出在主機往上游查的那一段，不在 slirp：

1. **guest**：每輪 90 次 `getent ahosts`（proxy／registry／download 三個名稱各 30 次），記下失敗次數和超過
   1 秒的次數。5 秒左右的延遲，代表 glibc／resolved 逾時後重試。再用 `resolvectl query --cache=no -t A|AAAA`
   分記錄類型量，排除 AAAA／IPv6 的問題（guest 沒有 IPv6 global 位址時，AAAA 不是原因）。
2. **主機**：用 `resolvectl statistics` 看 `Total Timeouts` 是否增加（這個數字只計 resolved 往上游的逾時）。
   用 `dig +time=2 +tries=1 @<上游>` 對 DHCP 給的每個上游各查 60 次，算逾時率；也可加 8.8.8.8、gateway
   作比較。逐台比對 A 記錄和 TTL 是否一致（`*.ardge.me` 在公開 DNS，每個上游都查得到）。
3. **判讀**：主機 stub 有快取，查起來穩定；guest 卻逾時，而且上游有一台掉包率明顯偏高，就是上游的問題，
   VM 的參數修不了。上游掉包是一陣一陣的，要在不同時間點多量幾次。
4. **試升前的閘門**：guest 連續 3 輪 × 90 次，0 失敗、沒有 5 秒逾時才上傳；上傳前再查 20 次。升級完成後，
   用 k3s journal 的 `Try again` 計數，確認升級期間有沒有 DNS 錯誤。OTA 的 download 階段預拉的 image
   不包含 Flux 的 controller，它們會在升級途中才拉，DNS 不穩就會讓後面的服務部署失敗。

## 8. 已知限制與未驗證的部分

- 經 monitor 送 `system_powerdown` 關機：用同等腳本實測過，約 1 分鐘乾淨關機，QEMU 和 swtpm 都會自己退出。
  `arx-vm stop` 這個指令本身還沒在實機跑過。
- `key`／`type`／`line` 送的是 serial 上的 VT100 序列，到不了 tty1／tty6；VGA console 用下面 §8.1 的指令。
- 下面 §8.1 的 `arx-vm` 指令本身沒有在實機跑過（`arx-vm` 需要對 KVM 主機的 key-only SSH）；
  背後的每一步都用同等腳本在實機驗證過。

### 8.1 tty1／tty6（VGA console）

`start`／`snapshot`／`restore` 開機時，經 `ARX_DEVICE_QEMU` 指向 `<vm>/qemu-with-monitor.sh`
（原樣呼叫 QEMU，只多加 `-monitor unix:<vm>/monitor.sock,server=on,wait=off`），所以除了跟 serial
mux 在一起的 monitor，還有一個**專用的 HMP socket**。VGA 相關指令都走這個 socket，**不切換 serial
mux**。用 Ctrl-A c 切換 mux 有風險：從 log 看不出目前在哪一邊；狀態弄反時，monitor 指令會被打進
serial 的 login 提示。

| 指令 | 做什麼 |
|------|--------|
| `vt <N>` | `sendkey ctrl-alt-fN`，切到 ttyN |
| `screen <file.png>`（或 `cap <file.png>`） | `screendump` 目前的 VT，PPM 轉 PNG 後傳回 |
| `tty-key <key>...` | 送 QEMU 的鍵名，例如 `down`、`up`、`ret`、`esc`、`tab`、`spc`、`f1`、`ctrl-c`、`shift-a`；`enter`、`space`、`escape` 會自動轉換 |
| `tty-type "<text>"` | 每個字元一個 sendkey（US 配置，大寫和符號會加 shift），最後送 Enter。不要用來輸入密碼 |
| `tty-login [N]` | 在 ttyN 的 getty（預設 6）以 owner 登入一次，見下方 |

實測結果（在 x86 實驗主機上用同等腳本驗證）：
- **sendkey 確實會進到 guest 的 PS/2 鍵盤**。guest 有 `AT Translated Set 2 keyboard`（i8042）；
  每送一個方向鍵，`/proc/interrupts` 的 IRQ 1 會加 4（按下和放開各 2 個 scancode byte）。
  arx-console 的游標確實會移動（down 和 up 都試過）。
  - 第一次試的時候看起來沒反應，原因是測試腳本把 `KEYS=down down` 當成前置參數，引號沒加，結果一個鍵都沒送出去。不是 QEMU 的問題。
  - 驗證按鍵有沒有送到，可以比對 IRQ 1 的計數。
- **`ctrl-alt-f6` 切到 tty6**，畫面是 `Ubuntu … tty6` 和 `login:`；`ctrl-alt-f1` 切回 arx-console。
- **screendump**：發行版的 QEMU 8.2 不接受 `-f png`，所以先存 PPM（1280×800），在主機用 Python
  標準庫轉成 PNG。
- **tty6 的 getty 登入**：用 owner 帳號 `ardge` 加 owner 密碼成功登入。PAM 走的是 arx-pam-oauth（journal 有
  `grantors=arx_pam_oauth … terminal=/dev/tty6 res=success`）。登入後輸入 `exit` 會回到 login 提示。
  - 登入前跑跟 serial 登入一樣的嚴格守門：oauth2/login 連續 2 分鐘回 200，verify 連續 3 次回 400。
  - 密碼一個字元一個字元送 sendkey，**不回顯**，輸出只印字元數。
  - 結果從 guest 的 journal 判斷（需要 `guest-ssh` 的 key），所以不必在畫面上打字確認。登入失敗時，在畫面上打字會被當成帳號送出。
  - 失敗時會寫 `console-login-failed` 標記（跟 `run-job` 共用），不會重試。
- 未初始化（pre-init）的 VM，tty6 的帳號是什麼**還沒實測**。arx-console 的 pre-init 帳密
  （`admin`／裝置序號）是用在 SSH 的，不一定適用於 tty6 的 getty。
- snapshot 的 `arx-vm` 版本、restore、`wait-ready`、`checkpoint`、`fail2ban`、`guest-ssh-key`、
  `guest-ssh`、`guest-sudo-nopasswd` 都只在本機容器內用假的 QEMU／swtpm／kubectl 模擬過
  （fail2ban API 與開 SSH 的步驟本身是手動實測過的）。
- 快照是冷快照：VM 經 monitor 的 `system_powerdown` 關機（不需要 root shell）。target.img 只比對大小。
- `arx-vm` 只用 SSH key 登入主機；主機若沒有 key 要先照
  [qemu-host.md](qemu-host.md#0-install-the-ssh-key-first) 裝。
- 以上實測都在 x86（q35 的 VGA＋PS/2）。arm64 的 tty1 改用 bochs-display＋usb-kbd，見 §8.3。

### 8.2 第二顆碟熱插拔（`add-nvme`、`del-nvme`）

用途：在不動 KVM 主機實體碟的情況下，讓「單碟」的 VM 在開機中多一顆碟、再拔掉，用來測試 API 跟著磁碟數變化的行為。

**為什麼要多一個 root port**：`qemu-device.sh` 用 q35，NVMe（00:02）和 virtio-net（00:03）
直接掛在 `pcie.0`。`pcie.0` 不接受熱插，內建的 AHCI 也不支援熱插，又沒有 USB controller。所以開機時
`qemu-with-monitor.sh` 會多加一個空的 root port：

```
-device pcie-root-port,id=hp1,chassis=1,slot=1,bus=pcie.0,addr=0x10
```

- 預設開啟。設 `ARX_QEMU_HOTPLUG=` 為空字串可以關掉。
- 位址固定在空的 00:10，既有裝置的位址不變。
- 已在開機中的 VM 不會自己多出這個 port，要 `stop`／`start` 一次（`restore` 也會重開）。

**單碟怎麼算**：guest 的 `lsblk` 會看到 `sda`…（`TRAN=iscsi`、`VIRTUAL-DISK`，是 Longhorn PVC
經 iSCSI 掛進來的）和 `sr0`（q35 內建 AHCI 上的空光碟機），這兩類都不是磁碟。單碟時只有 `nvme0n1`。

**做法**（`add-nvme` 和 `del-nvme` 內部做的事）：

```
qemu-img create -f raw <vm>/disk2.img <size>M            # sparse; nothing on the host's disks
drive_add 0 if=none,id=disk2,format=raw,file=<vm>/disk2.img
device_add nvme,id=nvme2,drive=disk2,serial=arx-qemu-disk2,bus=hp1
...
device_del nvme2                                         # guest releases the slot (pciehp); drive goes with it
```

**實測結果**（在 x86 實驗主機上用同等腳本驗證）：
- 加 root port 後重開：VM 正常開機。`lspci` 多了 `00:10.0 PCI bridge: QEMU PCIe Root port`，
  `/sys/bus/pci/slots` 有 slot。`enp0s3`、`nvme0n1` 沒改名，仍是單碟。
- guest kernel 支援熱插：`CONFIG_HOTPLUG_PCI_PCIE=y`、pciehp 已載入。
- `device_add` 後同一秒 guest 就出現 `nvme1n1`（20G，serial `arx-qemu-disk2`）。kernel 有一行
  `Ignoring bogus Namespace Identifiers`，是 QEMU NVMe 的正常訊息。
- `device_del` 後約 5 秒內 `nvme1n1` 消失（pciehp 的 attention button 流程）。
- 同等腳本第一次重開時，舊 QEMU 的 VNC port 還沒釋放就啟動，結果 `-vnc` 失敗、VM 沒起來。
  `launch_boot` 現在會先等 port 都釋放（最多 60 秒）。

**限制**：
- 一次只有一顆額外的碟（只有一個 root port）。
- 熱插的碟不會出現在 snapshot 裡；VM 重開或 restore 後就沒有了，`<vm>/disk2.img` 要用 `del-nvme`
  刪掉，或手動清理。
- `arx-vm add-nvme`／`del-nvme` 指令本身**未實測**。
- 只有 amd64 有 `hp1`；arm64（virt）不加 root port，`add-nvme` 會拒絕（§8.3）。

### 8.3 arch 自動選擇（amd64 / arm64）

同一份 `qemu.sh` 依 arch 自動切換，沒有 arm64 分支版本：

- **arch 的來源**（`qm_arch`）：`ARX_QEMU_ARCH` → 平台名稱（`*amd64*`、`dgx-*`、`*arm64*`）→ 主機
  `uname -m`。`ARX_QEMU_PLATFORM` 沒設時也從 `uname -m` 推：x86_64 → `generic-amd64`、aarch64 → `dgx-spark`。
- **QEMU binary**：遠端 script 裡寫的是 `@QBIN@`（例如 `pgrep -f "@QBIN@.*$W/"`），由 `qm_render`
  在送出前換成 `qemu-system-x86_64` 或 `qemu-system-aarch64`。所以 x86 送出的 script 跟改版前逐字相同。
- **開機時加掛的裝置**（`qemu-with-monitor.sh`，那一行在 script 中寫成 `@VM_DEVICES@`）：
  - amd64：空的 hot-plug root port `hp1`（§8.2）。
  - arm64：`-device bochs-display,romfile= -device qemu-xhci,id=kbd -device usb-kbd,bus=kbd.0`。
    `romfile=` 是必要的：沒有它 QEMU 會去找 x86 的 VGA BIOS `vgabios-bochs-display.bin`（在 seabios 套件，
    主機沒裝），找不到就直接拒絕啟動（.120 實測）。
    `virt` 沒有預設顯示裝置，也沒有 PS/2 鍵盤；dgx-spark 的 OS 帶了 `bochs.ko`、`usbhid.ko`，
    但**沒有 `virtio_gpu.ko`**，所以不能用 virtio-gpu-pci。
    tty1 顯示 arx-console：**已實測**（2026-11-19 .120，`screen` 截得到選單，`tty-key down/ret/spc/esc`
    照 arx-ctl-console 的 recipe 在 pre-init VM 上開 SSH 成功；初始化後 `ssh.service` 仍 enabled）。
- **machine、CPU、TPM、韌體都不由 `arx-vm` 決定**，而是由 `qemu-device.sh` 的 `apply_arch` 依平台的
  `arch:` 選擇：amd64 用 `q35`、OVMF、`tpm-tis`；arm64 用 `virt,gic-version=max`、AAVMF（no-secboot 優先）、
  `tpm-tis-device`；兩者在 KVM 下都用 `-cpu host`，TCG 下分別用 `qemu64`、`cortex-a72`。
  因此 `arx-vm` 裡沒有任何韌體路徑。
- **serial**：arm64 的 virt 是 PL011 `ttyAMA0`。dgx-spark 的 cmdline 最後一個 console 是
  `console=ttyAMA0,115200`，所以 serial getty 與 `run-job` 照常可用。
- **earlycon**：dgx-spark 的 `earlycon=uart,mmio32,0x16A00000` 在 virt 上照 repo 的說明只會漏掉最前面
  約 0.15 秒的輸出（Parallels 上則會 hang，見 arx-flow-flash）。如果 serial 卡在 EFI stub 之後就停下來查，
  不要自己修改 grub.cfg。
- GB10 是大小核（X925：cpu 5-9、15-19；A725：0-4、10-14）。`-cpu host` 預設不綁核；
  遇到 vCPU 異常時，備案是綁到 X925（`taskset`），但要先徵得同意。
