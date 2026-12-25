# MaoFan 主题自动同步（保留本地旁路流量补丁）

上游：`huladabang/luci-theme-maofan`（版本元数据 `https://mao.fan/openwrt/theme/latest.json`）

本仓库每天北京时间 11:17 检查上游最新版本；发现新版本后：
1. 下载上游 3 个 ipk 并校验 SHA256；
2. 解包合并到 `work/root`；
3. 应用 `custom/patches/*.patch`（旁路由按客户端 conntrack 方向统计上下行：collector.uc / snapshot.uc / dashboard.js / core.js）；
4. 校验补丁标记、JS 语法与 init 脚本语法，**补丁冲突则构建失败且不发布 Release**；
5. 剔除 `/etc/config/maofan`（用户配置）和 `/usr/libexec/maofan-upgrade.sh`（由路由器侧包装脚本接管）；
6. 写入 `usr/share/maofan/custom-build.json` 并发布 Release `v<上游版本>-custom`，内含固定名资产 `maofan-custom.tar.gz` 与 `.sha256`。

## 路由器侧

`/usr/sbin/maofan-update`（源码见 `router/maofan-update.sh`）：

- cron 每天 04:35 执行 `/usr/sbin/maofan-update --quiet`；
- 通过 `github.com/.../releases/latest` 的 302 跳转获取最新 tag（避免 `api.github.com` 匿名限流）；
- 下载资产（GitHub 直连失败自动回退 `ghfast.top` / `gh-proxy.com`），校验 SHA256、补丁标记与 ucode 语法；
- 备份所有将被替换的文件到 `/root/backup-maofan-custom/<时间>/backup.tar`（保留最近 4 份），覆盖安装后重启 `maofan-collector` 与 `rpcd`，并做健康检查；失败自动回滚；
- 把主题自带的 `/usr/libexec/maofan-upgrade.sh` 替换为调用本更新器的包装脚本，防止在 LuCI 页面点升级时覆盖本地补丁（旧脚本保留为 `.upstream`）。

常用命令：
- `/usr/sbin/maofan-update --check`：检查版本
- `/usr/sbin/maofan-update --dry-run`：下载并校验，不安装
- `/usr/sbin/maofan-update --force`：强制重装当前自定义版本
- `logread -e maofan-update`：查看日志

## 维护说明

上游大版本改动导致补丁冲突时，Actions 会失败且不发布新 Release；此时需要基于新上游文件更新 `custom/patches/*.patch`（当前补丁基于 v1.3.3，已验证可干净应用于 v1.3.4）。
