#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════════
#  §PHASE: STRATEGIST — The Correlation Engine (Bridge 4)
# ═══════════════════════════════════════════════════════════════════════════════

TARGET="$1"
TARGET_DIR="$2"
DB_FILE="$3"

[[ -z "$TARGET" || -z "$TARGET_DIR" || -z "$DB_FILE" ]] && exit 1
[[ ! -f "$DB_FILE" ]] && exit 0

if ! command -v sqlite3 >/dev/null 2>&1; then
    echo "[!] sqlite3 not found, skipping Strategist."
    exit 0
fi

LIB_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
[[ -f "$LIB_PATH/ui.sh" ]] && source "$LIB_PATH/ui.sh"
[[ -f "$LIB_PATH/tg_c2.sh" ]] && source "$LIB_PATH/tg_c2.sh"

echo ""
echo -e "\033[1;35m[✧] THE STRATEGIST: Analyzing Correlation Pathways...\033[0m"

LETHALITY_REPORT="${TARGET_DIR}/vulnerabilities/LETHALITY_REPORT.md"

# ─── THE BRAIN: SQL Correlation Logic ───
sqlite3 "$DB_FILE" <<EOF
CREATE TABLE IF NOT EXISTS attack_paths (
    chain_name TEXT,
    host TEXT,
    details TEXT,
    score INTEGER
);
DELETE FROM attack_paths;

-- Chain A (The Breach): Open Port + Sensitive URL + Leaked Secret
INSERT INTO attack_paths (chain_name, host, details, score)
SELECT 
    'Chain A (The Breach)',
    o.host_port,
    'Sensitive Path: ' || s.url || ' | Example Secret: ' || l.leak,
    95
FROM open_ports o
JOIN sensitive_urls s ON s.url LIKE '%' || o.host_port || '%'
JOIN leaked_secrets l ON 1=1
LIMIT 10;

-- Chain B (The Cloud Leak): S3 Bucket Exposure + AWS Key
INSERT INTO attack_paths (chain_name, host, details, score)
SELECT 
    'Chain B (The Cloud Leak)',
    n.url,
    'Exposed Bucket Context: ' || n.template || ' | Leaked Key: ' || l.leak,
    98
FROM nuclei_vulns n
JOIN leaked_secrets l ON (l.leak LIKE '%AKIA%' OR l.leak LIKE '%aws%')
WHERE (n.template LIKE '%s3%' OR n.info LIKE '%bucket%' OR n.info LIKE '%s3%')
LIMIT 10;

-- Chain C (The Auth Bypass): Validated Auth Bypass + API Endpoint
INSERT INTO attack_paths (chain_name, host, details, score)
SELECT 
    'Chain C (The Auth Bypass)',
    v.bypass,
    'Unreachable API now exposed: ' || a.url,
    100
FROM validated_bypasses v
JOIN api_endpoints a ON v.bypass LIKE '%' || a.url || '%'
LIMIT 10;
EOF

# ─── OUTPUT AND C2 REPORTING ───
output=$(sqlite3 "$DB_FILE" "SELECT chain_name, host, score, details FROM attack_paths ORDER BY score DESC;")

if [[ -n "$output" ]]; then
    mkdir -p "${TARGET_DIR}/vulnerabilities" 2>/dev/null || true
    echo "# ☠️ LETHALITY REPORT: CRITICAL ATTACK PATHS" > "$LETHALITY_REPORT"
    echo "Generated on: $(date)" >> "$LETHALITY_REPORT"
    echo "Target: ${TARGET}" >> "$LETHALITY_REPORT"
    echo "" >> "$LETHALITY_REPORT"

    alert_msg="☠️ <b>CRITICAL LETHALITY CHAINS DETECTED</b>%0ATarget: <code>${TARGET}</code>%0A"
    
    while IFS='|' read -r chain host score details; do
        [[ -z "$chain" ]] && continue
        
        # Console output
        echo -e "\033[1;31m[!!!] CRITICAL ATTACK PATH DETECTED:\033[0m ${host} is vulnerable to \033[1;33m${chain}\033[0m (Score: ${score})"
        echo -e "      ↳ ${details}"
        
        # Markdown file
        echo "## 🔴 ${chain} (Score: ${score})" >> "$LETHALITY_REPORT"
        echo "**Host/Vector:** \`${host}\`" >> "$LETHALITY_REPORT"
        echo "**Details:** ${details}" >> "$LETHALITY_REPORT"
        echo "---" >> "$LETHALITY_REPORT"
        
        # Append to Telegram message (truncate host for cleaner formatting)
        clean_host=$(echo "$host" | cut -c1-30)
        alert_msg+="%0A🔥 <b>${chain}</b> (Score: ${score})%0A<code>${clean_host}...</code>"
        
    done <<< "$output"
    
    echo -e "\n\033[1;32m[+] Strategist Report saved to: ${LETHALITY_REPORT}\033[0m"
    
    # Send Telegram alert
    if command -v tg_send >/dev/null 2>&1; then
        tg_send "${alert_msg}" "ALERT"
    fi
else
    echo -e "\033[1;32m[✓] Strategist Analysis Complete. No definitive lethality chains found.\033[0m"
fi
