#!/bin/sh
# Auto-update MaoFan theme from zheng-feifei/maofan-build while preserving
# local bypass traffic patches. Backs up and rolls back on failure.
set -eu

REPO="zheng-feifei/maofan-build"
ASSET="maofan-custom.tar.gz"
SUM_ASSET="${ASSET}.sha256"
STATE_FILE="/usr/share/maofan/custom-build.json"
BACKUP_ROOT="/root/backup-maofan-custom"
UPGRADE_BIN="/usr/libexec/maofan-upgrade.sh"
LOG_TAG="maofan-update"

CHECK=0
DRY_RUN=0
FORCE=0
QUIET=0

while [ "$#" -gt 0 ]; do
	case "$1" in
		--check) CHECK=1; shift ;;
		--dry-run) DRY_RUN=1; shift ;;
		--force) FORCE=1; shift ;;
		--quiet) QUIET=1; shift ;;
		--help|-h)
			echo "Usage: $0 [--check] [--dry-run] [--force] [--quiet]"
			echo "  --check    only compare installed version with latest custom release"
			echo "  --dry-run  download and verify assets, do not install"
			echo "  --force    reinstall even when already up to date"
			echo "  --quiet    suppress stdout (still logs to syslog)"
			exit 0
			;;
		*) shift ;;
	esac
done

log() {
	logger -t "$LOG_TAG" "$1" 2>/dev/null || true
	[ "$QUIET" -eq 0 ] && printf '%s\n' "$1" || true
}

fail() {
	log "ERROR: $1"
	exit 1
}

cleanup() {
	if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
	return 0
}
trap cleanup EXIT INT TERM

current_tag() {
	[ -f "$STATE_FILE" ] || return 0
	sed -n 's/.*"tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STATE_FILE" | head -n 1
}

latest_tag() {
	# Prefer the 302 Location header (api.github.com is often rate-limited anonymously)
	loc="$(curl -sSI -4 --max-time 12 "https://github.com/${REPO}/releases/latest" 2>/dev/null \
		| tr -d '\r' | sed -n 's/^location:.*\/\([^/]*\)$/\1/p' | tail -n 1 || true)"
	if [ -n "$loc" ]; then
		printf '%s\n' "$loc"
		return 0
	fi
	curl -fsSL --max-time 12 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null \
		| sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}

download() {
	fname="$1"
	base="https://github.com/${REPO}/releases/download/${TAG}"
	for url in \
		"${base}/${fname}" \
		"https://ghfast.top/${base}/${fname}" \
		"https://gh-proxy.com/${base}/${fname}"; do
		rm -f "$TMP_DIR/$fname"
		if curl -fsSL --connect-timeout 5 --max-time 60 -o "$TMP_DIR/$fname" "$url" && [ -s "$TMP_DIR/$fname" ]; then
			return 0
		fi
	done
	return 1
}

TAG="$(latest_tag || true)"
[ -n "$TAG" ] || fail "cannot resolve latest release tag"
CUR="$(current_tag || true)"
VER="$(printf '%s' "$TAG" | sed 's/^v//; s/-custom$//')"

if [ "$CHECK" -eq 1 ]; then
	if [ "$CUR" = "$TAG" ]; then
		log "Already up to date: $TAG"
	else
		log "Update available: ${CUR:-none} -> $TAG"
	fi
	exit 0
fi

if [ "$CUR" = "$TAG" ] && [ "$FORCE" -eq 0 ]; then
	log "Already up to date: $TAG"
	exit 0
fi

TMP_DIR="$(mktemp -d /tmp/maofan-update.XXXXXX)"
log "Updating MaoFan to $TAG (current: ${CUR:-none})"

download "$ASSET" || fail "download $ASSET failed"
download "$SUM_ASSET" || fail "download $SUM_ASSET failed"
grep "  ${ASSET}\$" "$TMP_DIR/$SUM_ASSET" | head -n 1 > "$TMP_DIR/verify.sums"
[ -s "$TMP_DIR/verify.sums" ] || fail "checksum file missing entry for $ASSET"
(cd "$TMP_DIR" && sha256sum -c verify.sums) || fail "SHA256 verification failed"

if [ "$DRY_RUN" -eq 1 ]; then
	log "Dry run OK: $TAG verified"
	exit 0
fi

mkdir -p "$TMP_DIR/root"
tar -xzf "$TMP_DIR/$ASSET" -C "$TMP_DIR/root" || fail "archive extraction failed"

# Verify local patches survived in the published artifact
grep -q 'wan_client_mode' "$TMP_DIR/root/usr/share/maofan/collector.uc" || fail "patch check failed: collector.uc"
grep -q 'bypass_uplink' "$TMP_DIR/root/usr/share/maofan/snapshot.uc" || fail "patch check failed: snapshot.uc"
grep -q 'isBypass' "$TMP_DIR/root/www/luci-static/resources/maofan/dashboard.js" || fail "patch check failed: dashboard.js"
grep -q '按客户端统计的下载速率' "$TMP_DIR/root/www/luci-static/resources/maofan/core.js" || fail "patch check failed: core.js"
grep -q "var VERSION = '${VER}'" "$TMP_DIR/root/www/luci-static/resources/maofan/dashboard.js" || fail "version mismatch in dashboard.js"

# Syntax check ucode files in a module-compatible directory
mkdir -p "$TMP_DIR/mfcheck"
for f in /usr/share/maofan/*.uc; do ln -sf "$f" "$TMP_DIR/mfcheck/$(basename "$f")"; done
rm -f "$TMP_DIR/mfcheck/collector.uc" "$TMP_DIR/mfcheck/snapshot.uc"
cp "$TMP_DIR/root/usr/share/maofan/collector.uc" "$TMP_DIR/mfcheck/collector.uc"
cp "$TMP_DIR/root/usr/share/maofan/snapshot.uc" "$TMP_DIR/mfcheck/snapshot.uc"
ucode -c -o /dev/null "$TMP_DIR/mfcheck/collector.uc" || fail "ucode syntax error: collector.uc"
ucode -c -o /dev/null "$TMP_DIR/mfcheck/snapshot.uc" || fail "ucode syntax error: snapshot.uc"

# Backup every file that will be replaced (excluding user config and our wrapper)
BACKUP_DIR="${BACKUP_ROOT}/$(date '+%Y%m%d-%H%M%S')"
mkdir -p "$BACKUP_DIR" "$TMP_DIR/backup"
backup_cnt=0
[ -f "$TMP_DIR/root/manifest.txt" ] || fail "manifest.txt missing from archive"
while IFS= read -r f; do
	[ -n "$f" ] || continue
	case "$f" in
		etc/config/maofan|usr/libexec/maofan-upgrade.sh|manifest.txt) continue ;;
	esac
	if [ -e "/$f" ] || [ -L "/$f" ]; then
		mkdir -p "$TMP_DIR/backup/$(dirname "$f")"
		cp -p "/$f" "$TMP_DIR/backup/$f"
		backup_cnt=$((backup_cnt + 1))
	fi
done < "$TMP_DIR/root/manifest.txt"
tar -czf "$BACKUP_DIR/backup.tar" -C "$TMP_DIR/backup" .
# Keep only last 4 backups
bcount="$(ls -1d "${BACKUP_ROOT}"/* 2>/dev/null | wc -l)"
if [ "$bcount" -gt 4 ]; then
	ls -1d "${BACKUP_ROOT}"/* | sort | head -n $((bcount - 4)) | while IFS= read -r old; do
		rm -rf "$old"
	done
fi

rollback() {
	log "Rolling back from $BACKUP_DIR/backup.tar"
	tar -xzf "$BACKUP_DIR/backup.tar" -C / 2>/dev/null || true
	/etc/init.d/maofan-collector restart >/dev/null 2>&1 || true
	/etc/init.d/rpcd reload >/dev/null 2>&1 || true
}

# Install patched upstream files
tar -xzf "$TMP_DIR/$ASSET" -C / || { rollback; fail "install extraction failed"; }

# Replace the built-in upgrader with a wrapper so UI upgrades cannot wipe patches
if ! grep -q 'maofan-update' "$UPGRADE_BIN" 2>/dev/null; then
	[ -f "$UPGRADE_BIN" ] && [ ! -f "${UPGRADE_BIN}.upstream" ] && mv -f "$UPGRADE_BIN" "${UPGRADE_BIN}.upstream"
	cat > "$UPGRADE_BIN" <<'WRAP'
#!/bin/sh
# Wrapper: route MaoFan online upgrades through the patch-preserving updater
exec /usr/sbin/maofan-update --force "$@" </dev/null >/dev/null 2>&1 &
WRAP
	chmod 0755 "$UPGRADE_BIN"
fi

/etc/init.d/maofan-collector restart >/dev/null 2>&1 || true
/etc/init.d/rpcd reload >/dev/null 2>&1 || true

# Health check: daemon alive, snapshot valid, patched frontend served
ok=0
i=0
while [ "$i" -lt 15 ]; do
	snap="$(echo '{"history":false}' | /usr/libexec/rpcd/maofan call snapshot 2>/dev/null || true)"
	if printf '%s' "$snap" | grep -q '"bypass": true' \
		&& printf '%s' "$snap" | grep -q '"latest_rate"' \
		&& grep -q 'isBypass' /www/luci-static/resources/maofan/dashboard.js; then
		ok=1
		break
	fi
	i=$((i + 1))
	sleep 2
done

if [ "$ok" -ne 1 ]; then
	rollback
	fail "health check failed, rolled back"
fi

log "Successfully installed $TAG (backup: $BACKUP_DIR)"
exit 0
