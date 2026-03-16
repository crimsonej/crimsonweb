#!/usr/bin/env bash
# SQLite Aggregator for CrimsonWeb
# Parses raw text/log logs and imports them into a SQLite database

TARGET="$1"
TARGET_DIR="$2"

if [[ -z "$TARGET" || -z "$TARGET_DIR" ]]; then
    exit 1
fi

if ! command -v sqlite3 >/dev/null 2>&1; then
    echo "[!] sqlite3 not found, skipping database export."
    exit 0
fi

DB_FILE="${TARGET_DIR}/spiderweb.db"

# Create schema
sqlite3 "$DB_FILE" <<EOF
CREATE TABLE IF NOT EXISTS live_urls (url TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS open_ports (host_port TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS js_files (url TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS nuclei_vulns (template TEXT, severity TEXT, url TEXT, info TEXT);
CREATE TABLE IF NOT EXISTS leaked_secrets (leak TEXT UNIQUE);
-- §STRATEGIST DEPENDENCIES
CREATE TABLE IF NOT EXISTS sensitive_urls (url TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS api_endpoints (url TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS validated_bypasses (bypass TEXT UNIQUE);
EOF

echo "[*] Exporting results to SQLite ($DB_FILE)..."

# 1. Live URLs
if [[ -s "${TARGET_DIR}/websites/live_urls.txt" ]]; then
    while read -r url; do
        [[ -z "$url" ]] && continue
        sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO live_urls (url) VALUES ('${url}');"
    done < "${TARGET_DIR}/websites/live_urls.txt"
fi

# 2. Open Ports
if [[ -s "${TARGET_DIR}/websites/open_ports_raw.txt" ]]; then
    while read -r port; do
        [[ -z "$port" ]] && continue
        sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO open_ports (host_port) VALUES ('${port}');"
    done < "${TARGET_DIR}/websites/open_ports_raw.txt"
fi

# 3. JS Files
if [[ -s "${TARGET_DIR}/websites/js_urls.txt" ]]; then
    while read -r js; do
        [[ -z "$js" ]] && continue
        sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO js_files (url) VALUES ('${js}');"
    done < "${TARGET_DIR}/websites/js_urls.txt"
fi

# 4. Leaked Secrets
if [[ -s "${TARGET_DIR}/websites/leaked_secrets.txt" ]]; then
    while read -r leak; do
        [[ -z "$leak" ]] && continue
        safe_leak=$(echo "$leak" | sed "s/'/''/g")
        sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO leaked_secrets (leak) VALUES ('${safe_leak}');"
    done < "${TARGET_DIR}/websites/leaked_secrets.txt"
fi

# 5. Nuclei Vulns (JSON parsing)
if [[ -f "${TARGET_DIR}/vulnerabilities/nuclei_results.json" ]] && command -v jq >/dev/null 2>&1; then
    jq -c '{template_id, severity, "matched-at", info: .info.name}' "${TARGET_DIR}/vulnerabilities/nuclei_results.json" 2>/dev/null | \
    while read -r line; do
        template=$(echo "$line" | jq -r '.template_id' 2>/dev/null | sed "s/'/''/g")
        severity=$(echo "$line" | jq -r '.severity' 2>/dev/null | sed "s/'/''/g")
        url=$(echo "$line" | jq -r '."matched-at"' 2>/dev/null | sed "s/'/''/g")
        info=$(echo "$line" | jq -r '.info' 2>/dev/null | sed "s/'/''/g")
        sqlite3 "$DB_FILE" "INSERT INTO nuclei_vulns (template, severity, url, info) VALUES ('${template}', '${severity}', '${url}', '${info}');"
    done
fi

# 6. Sensitive URLs
if [[ -s "${TARGET_DIR}/websites/sensitive_urls.txt" ]]; then
    while read -r url; do
        [[ -z "$url" ]] && continue
        sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO sensitive_urls (url) VALUES ('${url}');"
    done < "${TARGET_DIR}/websites/sensitive_urls.txt"
fi

# 7. API Endpoints
if [[ -s "${TARGET_DIR}/websites/api_endpoints.txt" ]]; then
    while read -r url; do
        [[ -z "$url" ]] && continue
        sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO api_endpoints (url) VALUES ('${url}');"
    done < "${TARGET_DIR}/websites/api_endpoints.txt"
fi

# 8. Validated Auth Bypasses (Unified from Keymaster and Crimson-Gate EXPLOITS)
VAULT_PATH="$(dirname "$TARGET_DIR")"
for bypass_file in "${TARGET_DIR}/vulnerabilities/validated_auth_bypasses.txt" "${VAULT_PATH}/EXPLOITS/auth_bypass_success.txt"; do
    if [[ -s "$bypass_file" ]]; then
        while read -r bypass; do
            [[ -z "$bypass" ]] && continue
            safe_bypass=$(echo "$bypass" | sed "s/'/''/g")
            sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO validated_bypasses (bypass) VALUES ('${safe_bypass}');"
        done < "$bypass_file"
    fi
done

# 9. Shadow Keys (Merged into leaked_secrets)
if [[ -s "${TARGET_DIR}/intelligence/shadow_keys.txt" ]]; then
    while read -r leak; do
        [[ -z "$leak" ]] && continue
        safe_leak=$(echo "$leak" | sed "s/'/''/g")
        sqlite3 "$DB_FILE" "INSERT OR IGNORE INTO leaked_secrets (leak) VALUES ('${safe_leak}');"
    done < "${TARGET_DIR}/intelligence/shadow_keys.txt"
fi

# ─── PIPELINE SYNCHRONIZATION: Bridge 4 (The Strategist) ───
if [[ -x "$(dirname "$0")/../core/strategist.sh" ]]; then
    "$(dirname "$0")/../core/strategist.sh" "$TARGET" "$TARGET_DIR" "$DB_FILE"
fi

echo "[✓] Database export complete."
