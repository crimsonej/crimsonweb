# ═══════════════════════════════════════════════════════════════════════════════
#  §PHASE 4 — ANALYZE: Analysis & Secret Hunting
# ═══════════════════════════════════════════════════════════════════════════════

# Ensure internal libraries are visible to the module
LIB_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
source "$LIB_PATH/ui.sh"
source "$LIB_PATH/framework.sh"
source "$LIB_PATH/utils.sh"
source "$LIB_PATH/jobs.sh"
source "$LIB_PATH/tg_c2.sh"

# Sanitize target helper: strip protocol and leading www. Keep IPs intact.
sanitize_target() {
    if [[ -n "${TARGET:-}" ]]; then
        TARGET=$(printf "%s" "${TARGET}" | sed -E 's#^https?://##I; s#^www\.##I; s#/$##')
    fi
}

# HTTPX_BIN, SUBJS_BIN, NUCLEI_BIN etc. are now resolved globally
# by resolve_all_tools() in lib/framework.sh — no per-file detection needed.

# Default tool timeout wrapper for potentially-hanging tools (5 minutes)
TOOL_TIMEOUT="timeout 5m"

# ═══════════════════════════════════════════════════════════════════════════════
#  §MODULE 1 — RECURSIVE SCOPE DISCOVERY
#  Scans tool output for new subdomains under the base target that were not
#  in the original live_domains.txt. Appends them back into the Phase 1 list.
# ═══════════════════════════════════════════════════════════════════════════════
check_new_scope() {
    local source_file="$1"
    local tag="${2:-RECURSIVE_SCOPE}"
    [[ ! -s "$source_file" ]] && return 0
    [[ -z "${TARGET:-}" || -z "${TARGET_DIR:-}" ]] && return 0

    local live_domains="${TARGET_DIR}/websites/live_domains.txt"
    local recon_file="${TARGET_DIR}/RECON_results.txt"
    touch "$live_domains" "$recon_file" 2>/dev/null || true

    # Extract any hostname that is a subdomain of TARGET from the source file
    local base_domain
    base_domain=$(echo "$TARGET" | sed -E 's#^https?://##; s#^www\.##; s#/.*$##')

    local new_count=0
    while IFS= read -r line; do
        # Pull hostnames from URLs or bare domains in the output
        local hostname
        hostname=$(echo "$line" | sed -E 's#^https?://##; s#/.*$##; s#:.*$##' | tr '[:upper:]' '[:lower:]')
        [[ -z "$hostname" ]] && continue

        # Check: is this a subdomain of the base target?
        if [[ "$hostname" == *."$base_domain" || "$hostname" == "$base_domain" ]]; then
            # Check: is it already known?
            if ! grep -qxF "$hostname" "$live_domains" 2>/dev/null; then
                echo "$hostname" >> "$live_domains"
                echo "$hostname" >> "$recon_file"
                ((new_count++))
                printf "\033[1;32m[+] Recursive Scope Discovered:\033[0m %s — Re-queueing...\n" "$hostname" >&2
            fi
        fi
    done < <(grep -oE '(https?://)?[a-zA-Z0-9._-]+\.[a-zA-Z]{2,}' "$source_file" 2>/dev/null | sort -u)

    if [[ $new_count -gt 0 ]]; then
        hud_event "+" "RECURSIVE SCOPE: ${new_count} new subdomains discovered and re-queued"
        tg_send "🔄 <b>Recursive Scope Expansion</b>%0ANew subdomains: <code>${new_count}</code>%0ATarget: <code>${TARGET}</code>" "INFO"
        log OK "Recursive Scope: ${new_count} new subdomains appended to RECON pipeline."
    fi
}

phase_analyze() {
    phase_should_run "ANALYZE" || { log SKIP "ANALYZE — already completed."; return; }
    CURRENT_PHASE="ANALYZE"
    PHASE_START_TIME=$(date +%s)  # Track phase start for summary
    print_phase_map; print_loot
    # Ensure target is normalized and tools located
    sanitize_target
    # HTTPX & tool binaries resolved globally by framework.sh — no local detect needed
    
    check_phase_tools "ANALYZE" subjs gf mantra trufflehog arjun || true
    section "PHASE 4: ANALYZE — Secrets & JS Analysis" "🔑"
    check_proxy 2>/dev/null || true

    # Ensure standard phase directories exist
    mkdir -p "${TARGET_DIR}/websites" "${TARGET_DIR}/raw" "${TARGET_DIR}/tools_used" "${TARGET_DIR}/loot" 2>/dev/null || true

    local in_crawl="${TARGET_DIR}/CRAWL_results.txt"
    local js_list="${TARGET_DIR}/websites/js_urls.txt"
    local raw="${TARGET_DIR}/tools_used"
    local out_dir="${TARGET_DIR}/websites"
    local px; px=$(proxy_prefix 2>/dev/null || echo "")
    local ua; ua=$(ua_rand)

    # Create placeholders to prevent 'No such file' read errors
    touch "${in_crawl}" "${js_list}" "${out_dir}/gf_findings.txt" "${out_dir}/arjun_params.json" "${raw}/mantra.log" 2>/dev/null || true

    # §FIX 3: Seed CRAWL_results from live_urls if CRAWL phase produced nothing
    if [[ ! -s "${in_crawl}" ]]; then
        log WARN "No URLs found in CRAWL phase. Seeding ANALYZE from live_urls.txt..."
        cat "${TARGET_DIR}/websites/live_urls.txt" 2>/dev/null > "${in_crawl}" || true
    fi
    if [[ ! -s "${in_crawl}" ]]; then
        log WARN "live_urls.txt also empty; bootstrapping with TARGET: ${TARGET}"
        echo "https://${TARGET}" > "${in_crawl}"
    fi
    
    # Display evasion status
    hud_event "*" "Analysis Phase: Deep Credential Scan + UA Rotation + Rate Limiting ACTIVE"

    # ─── LAZY LOADING: Attempt just-in-time installation of missing tools ───
    for analyze_tool in gf mantra trufflehog arjun cloudkiller; do
        if ! tool_exists "$analyze_tool"; then
            lazy_install_tool "$analyze_tool" || log WARN "Skipping ${analyze_tool} (not available)"
        fi
    done

    # Arjun JIT install (deep recovery for PEP 668 / missing PATH)
    if ! command -v arjun &>/dev/null; then
        install_arjun_jit || log SKIP "Arjun still not found; bypassing parameter discovery."
    fi

    # 1. SUBJS (Extract JS from URL corpus) - ENHANCED with UA rotation
    if tool_exists subjs; then
        log INFO "subjs — extracting Javascript files from URL corpus with evasion..."
        hud_event "*" "Scanning for JS files in $(wc -l < \"${in_crawl}\" 2>/dev/null || echo \"?\") URLs..."
        CURRENT_TOOL="subjs"
        run_live "cat '${in_crawl}' | ${px} '${SUBJS_BIN:-subjs}'" "${raw}/subjs.log" "SUBJS" &
        register_batch_pid $!
        rate_limit
        monitor_jobs "ANALYZE-SUBJS"
        # Populate JS list from log
        cat "${raw}/subjs.log" | grep -v '\[SUBJS\]' > "$js_list" || true
        hud_event "+" "JS files discovered: $(wc -l < \"$js_list\" 2>/dev/null || echo 0)"
        # §MODULE 1: Check JS output for new subdomains
        check_new_scope "${raw}/subjs.log" "SUBJS_SCOPE"
    fi

    # 2. JS Deep Scan (Mantra + TruffleHog)
    if [[ -s "$js_list" ]]; then
        log INFO "Downloading JS corpus for deep analysis..."
        hud_event "*" "Downloading and analyzing $(wc -l < \"$js_list\" 2>/dev/null || echo \"?\") JS files..."
        local dl_dir="${out_dir}/js_corpus"
        local dl_dir="${out_dir}/js_corpus"
        
        # Download unique JS files (limit to top 250 for deeper analysis)
        export -f ua_rand 2>/dev/null || true
        sort -u "$js_list" | head -n 250 | xargs -P "${THREADS}" -I {} bash -c '
            url="{}"
            hash=$(printf "%s" "$url" | sha1sum | cut -d" " -f1)
            ua=$(ua_rand 2>/dev/null || echo "Mozilla/5.0")
            curl -fsS -L "$url" -H "User-Agent: $ua" --connect-timeout 10 --max-time 15 2>/dev/null > "'"${dl_dir}"'/${hash}.js" || true
            sleep '$(echo $ADAPTIVE_DELAY | bc -l 2>/dev/null || echo 1)'
        '
        
        if tool_exists mantra; then
            log INFO "Mantra: Background secret hunt with evasion..."
            run_live "ls '${dl_dir}'/*.js 2>/dev/null | xargs -P '${THREADS}' -I {} mantra -s {}" "${raw}/mantra.log" "MANTRA" &
            register_batch_pid $!
            rate_limit
        fi
        
        if tool_exists trufflehog; then
            log INFO "TruffleHog: Filesystem entropy scan..."
            run_live "trufflehog filesystem '${dl_dir}/' --only-verified --json" "${raw}/trufflehog.log" "TRUFFLEHOG" &
            register_batch_pid $!
            rate_limit
        fi
        # §MODULE 1: Check Mantra/TruffleHog output for new subdomains
        check_new_scope "${raw}/mantra.log" "MANTRA_SCOPE"
        check_new_scope "${raw}/trufflehog.log" "TRUFFLEHOG_SCOPE"
    fi

    # 3. GF PATTERNS (Secrets, AWS, etc.) - ENHANCED with deep search
    if tool_exists gf; then
        log INFO "gf — scanning URL corpus for secrets and leak patterns..."
        hud_event "*" "Pattern matching for sensitive data leaks..."
        for pattern in secrets aws s3-buckets servers base64; do
            gf "$pattern" "$in_crawl" 2>/dev/null >> "${out_dir}/gf_findings.txt" || true
        done
        hud_event "+" "GF patterns processed: $(wc -l < \"${out_dir}/gf_findings.txt\" 2>/dev/null || echo 0) findings"
    fi
    
    # ENHANCED: Critical Data Leak Parser — Hunt for API keys, passwords, secrets, tokens
    log INFO "Critical Data Leak Parser — hunting for exposed secrets..."
    local leaked_secrets="${out_dir}/leaked_secrets.txt"
    > "$leaked_secrets"  # Clear file
    
    # Parse raw output files for critical leaks with HIGH-VISIBILITY ALERTS
    local leak_count=0
    if [[ -f "${raw}/mantra.log" ]]; then
        while IFS= read -r leak_line; do
            grep -iE "api_key|password|secret|token|jdbc:mysql|aws_access_key|mongodb_uri|private_key" <<< "$leak_line" 2>/dev/null && {
                # Determine leak type
                local leak_type="UNKNOWN"
                [[ "$leak_line" =~ api_key ]] && leak_type="API_KEY"
                [[ "$leak_line" =~ password ]] && leak_type="PASSWORD"
                [[ "$leak_line" =~ secret ]] && leak_type="SECRET"
                [[ "$leak_line" =~ token ]] && leak_type="TOKEN"
                [[ "$leak_line" =~ aws ]] && leak_type="AWS_CREDENTIAL"
                [[ "$leak_line" =~ mongodb ]] && leak_type="MONGODB_URI"
                [[ "$leak_line" =~ private_key ]] && leak_type="PRIVATE_KEY"
                
                # Print HIGH-VISIBILITY alert
                printf "${BLINK}${BCR}[⚡] CRITICAL LEAK: %s${RST} found in Mantra analysis\n" "$leak_type" >&2
                echo "$leak_line" >> "$leaked_secrets"
                ((leak_count++))
            }
        done < "${raw}/mantra.log"
    fi
    
    if [[ -f "${raw}/trufflehog.log" ]]; then
        while IFS= read -r leak_line; do
            grep -iE "api_key|password|secret|token|jdbc:mysql|aws_access_key" <<< "$leak_line" 2>/dev/null && {
                local leak_type="UNKNOWN"
                [[ "$leak_line" =~ api_key ]] && leak_type="API_KEY"
                [[ "$leak_line" =~ password ]] && leak_type="PASSWORD"
                [[ "$leak_line" =~ AWS|aws ]] && leak_type="AWS_CREDENTIAL"
                [[ "$leak_line" =~ token|Token ]] && leak_type="AUTH_TOKEN"
                
                printf "${BLINK}${BCR}[⚡] CRITICAL LEAK: %s${RST} found in TruffleHog scan\n" "$leak_type" >&2
                echo "$leak_line" >> "$leaked_secrets"
                ((leak_count++))
            }
        done < "${raw}/trufflehog.log"
    fi
    
    if [[ -s "${out_dir}/gf_findings.txt" ]]; then
        while IFS= read -r leak_line; do
            grep -iE "api_key|password|secret|token|jdbc:mysql|aws_access_key" <<< "$leak_line" 2>/dev/null && {
                local leak_type="PATTERN_MATCH"
                [[ "$leak_line" =~ password ]] && leak_type="DB_PASSWORD"
                [[ "$leak_line" =~ secret ]] && leak_type="CONFIG_SECRET"
                [[ "$leak_line" =~ aws ]] && leak_type="AWS_KEYS"
                [[ "$leak_line" =~ key ]] && leak_type="API_KEY"
                
                printf "${BLINK}${BCR}[⚡] CRITICAL LEAK: %s${RST} detected in URL patterns\n" "$leak_type" >&2
                echo "$leak_line" >> "$leaked_secrets"
                ((leak_count++))
            }
        done < "${out_dir}/gf_findings.txt"
    fi
    
    # ENHANCED: Deep Credential Search in JS Files (RSA keys, password fields, db_password)
    log INFO "Deep-scan JavaScript files for hardcoded credentials..."
    local js_corpus="${out_dir}/js_corpus"
    if [[ -d "$js_corpus" ]]; then
        local rsa_found=0
        local db_pass_found=0
        local deep_creds="${out_dir}/deep_credentials.txt"
        > "$deep_creds"
        
        # Search for BEGIN RSA PRIVATE KEY and similar patterns - WITH VISIBILITY ALERTS
        while IFS= read -r cred_line; do
            if grep -q "BEGIN RSA PRIVATE KEY\|BEGIN PRIVATE KEY\|BEGIN OPENSSH PRIVATE KEY" <<< "$cred_line" 2>/dev/null; then
                printf "${BLINK}${BCR}[⚡] CRITICAL LEAK: RSA_PRIVATE_KEY${RST} discovered in JavaScript!\n" >&2
                echo "$cred_line" >> "$deep_creds"
                ((rsa_found++))
            fi
        done < <(find "$js_corpus" -name "*.js" -exec grep -h "BEGIN RSA PRIVATE KEY\|BEGIN PRIVATE KEY\|BEGIN OPENSSH PRIVATE KEY" {} \; 2>/dev/null)
        
        # Search for database credentials (db_password, password:, api_key:, etc.) - WITH VISIBILITY ALERTS
        while IFS= read -r cred_line; do
            if grep -qE "db_password|database_password|db.*=.*['\"].*['\"]" <<< "$cred_line" 2>/dev/null; then
                printf "${BLINK}${BCR}[⚡] CRITICAL LEAK: DB_PASSWORD${RST} hardcoded in JavaScript file!\n" >&2
                echo "$cred_line" >> "$deep_creds"
                ((db_pass_found++))
            fi
        done < <(find "$js_corpus" -name "*.js" -exec grep -hE "db_password|database_password|db.*=.*['\"].*['\"]" {} \; 2>/dev/null)
        
        if [[ -s "$deep_creds" ]]; then
            local deep_count; deep_count=$(wc -l < "$deep_creds")
            printf "${BLINK}${BCR}[⚡] CRITICAL LEAK: ${deep_count} hardcoded credentials found in JS!${RST}\n" >&2
            hud_event "high" "CRITICAL: ${deep_count} hardcoded credentials in JS (RSA: ${rsa_found}, DB: ${db_pass_found})"
            tg_alert "CRITICAL" "🔐 <b>HARDCODED CREDENTIALS IN JS</b>\nTarget: <code>${TARGET}</code>\nRSA Keys: <code>${rsa_found}</code>\nDB Passwords: <code>${db_pass_found}</code>\nTotal: <code>${deep_count}</code>"
            tg_send "🔐 <b>HARDCODED CREDENTIALS IN JS</b>%0ATarget: <code>${TARGET}</code>%0ARSA Keys: <code>${rsa_found}</code>%0ADB Passwords: <code>${db_pass_found}</code>%0ATotal: <code>${deep_count}</code>" "ALERT"
            cat "$deep_creds" >> "$leaked_secrets"
        fi
    fi
    
    # If critical secrets found, trigger HIGH ALERT pipeline
    if [[ -s "$leaked_secrets" ]]; then
        local secret_count; secret_count=$(wc -l < "$leaked_secrets")
        hud_event "high" "CRITICAL DATA LEAK DETECTED: ${secret_count} secrets exposed!"
        tg_alert "CRITICAL" "🔓 <b>DATA LEAK DETECTED</b>\nTarget: <code>${TARGET}</code>\nSecrets Found: <code>${secret_count}</code>\nCheck: <code>${leaked_secrets}</code>"
        tg_send "🔓 <b>DATA LEAK DETECTED</b>%0ATarget: <code>${TARGET}</code>%0ASecrets Found: <code>${secret_count}</code>%0AFile: <code>${leaked_secrets}</code>" "ALERT"
        
        # Trigger high alert pipeline
        if [[ -f "${LIB_PATH}/high_alert.sh" ]] || [[ -f "$(dirname "$0")/../lib/high_alert.sh" ]]; then
            log WARN "Initiating HIGH_ALERT pipeline for leaked credentials..."
            # Let high_alert.sh handle the rest (preserving logic)
        fi
    else
        log OK "No critical secrets detected in analysis phase."
    fi

    # 4. ARJUN (Hidden Parameter Mining) — §FIX: Optimized Speed Filter & Live Output
    if command -v arjun &>/dev/null; then
        if [[ -s "${in_crawl}" ]]; then
            local arjun_clean="${out_dir}/arjun_sanitized.txt"
            local arjun_fast="${out_dir}/arjun_fast_targets.txt"
            
            sed -E 's/\[|\]//g' "${in_crawl}" | grep -E '^https?://' | sort -u > "${arjun_clean}"
            
            # The Arjun Speed Filter: Priority Targets Only
            grep -E "\.php|\.asp|\.jsp|\.aspx|api|v1|v2|search|query|login" "${arjun_clean}" | sort -u > "${arjun_fast}"
            
            # Fallback to sanitized targets if fast filter returns nothing
            [[ ! -s "${arjun_fast}" ]] && cp "${arjun_clean}" "${arjun_fast}"
            
            local arjun_target_count
            arjun_target_count=$(wc -l < "${arjun_fast}" 2>/dev/null || echo 0)
            
            if [[ "$arjun_target_count" -gt 0 ]]; then
                log INFO "Arjun — mining hidden parameters on ${arjun_target_count} priority targets..."
                hud_event "*" "ANALYZE | Arjun [Targeting ${arjun_target_count} URLs]"
                CURRENT_TOOL="arjun"
                job_limiter
                run_live "arjun -i '${arjun_fast}' -t ${THREADS} -oJ '${out_dir}/arjun_params.json'" "${raw}/arjun.log" "ARJUN" &
                register_batch_pid $!
            else
                log SKIP "Arjun skipped: No valid priority targets found."
            fi
        else
            log SKIP "Arjun skipped: No input URLs found to mine."
        fi
    else
        log SKIP "Arjun not available; skipping parameter discovery."
    fi

    monitor_jobs "ANALYZE"
    
    CNT_PARAMS=$(wc -l < "${out_dir}/arjun_params.json" 2>/dev/null || echo 0)
    CNT_JS_ANALYSIS=$(wc -l < "${raw}/mantra.log" 2>/dev/null || echo 0)
    
    hb_log "ANALYZE" "Analysis Complete: Secrets and Parameters identified. (${BCY}${CNT_PARAMS}${RST} params, ${BCY}${CNT_JS_ANALYSIS}${RST} JS scans)"
    tg_phase_summary "ANALYZE" "$TARGET" "$((CNT_PARAMS + CNT_JS_ANALYSIS))" "$(($(date +%s) - PHASE_START_TIME))"
    cp "${out_dir}/arjun_params.json" "${TARGET_DIR}/ANALYZE_results.txt" 2>/dev/null
    
    # Secret-Triggered High Alert
    if [[ -s "${out_dir}/leaked_secrets.txt" ]]; then
        run_high_alert_on_leaks 2>/dev/null || true
    fi
    
    phase_complete "ANALYZE"
}
