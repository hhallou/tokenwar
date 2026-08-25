#!/usr/bin/env bats
# Tests for gain.sh — aggregates per-tool token savings.

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../scripts/gain.sh"
    [ -x "$SCRIPT" ] || skip "gain.sh not executable"

    export HOME="$(mktemp -d)"
    MOCK_BIN="$(mktemp -d)"
    export ORIG_PATH="$PATH"
    export PATH="$MOCK_BIN:$PATH"
    mkdir -p "$HOME/.claude/tokenwar"
}

teardown() {
    rm -rf "$HOME" "$MOCK_BIN"
    export PATH="$ORIG_PATH"
}

mock_rtk() {
    cat > "$MOCK_BIN/rtk" <<EOF
#!/usr/bin/env bash
[[ "\$1" == "gain" ]] && cat <<RTKOUT
RTK Token Savings
Total commands:    18956
Tokens saved:      44.7M (68.3%)
RTKOUT
EOF
    chmod +x "$MOCK_BIN/rtk"
}

@test "RTK parsed from rtk gain output" {
    mock_rtk
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"RTK"*"44.7M"* ]]
}

@test "TOTAL line present" {
    mock_rtk
    run bash "$SCRIPT"
    [[ "$output" == *"TOTAL"* ]]
}

@test "claude-mem N/A when native store missing" {
    mock_rtk
    # no ~/.claude-mem/chroma-sync-state.json in the isolated HOME
    run bash "$SCRIPT"
    [[ "$output" == *"claude-mem"*"N/A"* ]]
}

@test "claude-mem reads counts from chroma-sync-state.json" {
    mock_rtk
    mkdir -p "$HOME/.claude-mem"
    cat > "$HOME/.claude-mem/chroma-sync-state.json" <<'EOF'
{
  "projA": {"observations": 20000, "summaries": 5000, "prompts": 999},
  "projB": {"observations": 0,     "summaries": 0,     "prompts": 10}
}
EOF
    run bash "$SCRIPT"
    # (20000+5000) items × MEM_EST_TOKENS_PER_ITEM(40) = 1,000,000 → "1.0M"
    [[ "$output" == *"claude-mem"*"1.0M"* ]]
    [[ "$output" == *"25000 obs"* || "$output" == *"20000 obs"* ]]
}

@test "caveman is always N/A (no telemetry surface)" {
    mock_rtk
    run bash "$SCRIPT"
    [[ "$output" == *"caveman"*"N/A"*"style-only"* ]]
}

@test "ctx_stats absence → context-mode shows N/A" {
    mock_rtk
    unset CTX_STATS_JSON
    run bash "$SCRIPT"
    [[ "$output" == *"context-mode"*"N/A"* ]]
}

@test "rtk absent → RTK shows N/A" {
    # no rtk binary
    run bash "$SCRIPT"
    [[ "$output" == *"RTK"*"N/A"* ]]
}

@test "pxpipe N/A when native events log missing" {
    mock_rtk
    run bash "$SCRIPT"
    [[ "$output" == *"pxpipe"*"N/A"*"events log not found"* ]]
}

@test "pxpipe reads saved tokens from native events log" {
    mock_rtk
    mkdir -p "$HOME/.pxpipe"
    cat > "$HOME/.pxpipe/events.jsonl" <<'EOF'
{"saved_tokens":1200,"applied":true}
{"baseline_input_eff":5000,"actual_input_eff":3000,"applied":true}
{"baseline_tokens":1000,"actual_tokens":900,"applied":false}
EOF
    run bash "$SCRIPT"
    [[ "$output" == *"pxpipe"*"3.2K"* ]]
    [[ "$output" == *"2 compressed requests"* ]]
}

mock_rtk_monthly() {
    cat > "$MOCK_BIN/rtk" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "gain" && "$2" == "--monthly" ]]; then
cat <<RTKOUT
M Monthly Breakdown (2 monthlys)
Month         Cmds      Input     Output      Saved   Save%     Time
2026-03       5915      21.2M       2.8M      18.4M   86.7%     7.4s
2026-04      10022      37.6M      13.7M      23.9M   63.5%    24.1s
TOTAL        15937      58.8M      16.5M      42.3M   71.9%    18.0s
RTKOUT
elif [[ "$1" == "gain" ]]; then
cat <<RTKOUT2
RTK Token Savings
Total commands:    15937
Tokens saved:      42.3M (71.9%)
RTKOUT2
fi
EOF
    chmod +x "$MOCK_BIN/rtk"
}

@test "monthly value table renders per-month \$ from rtk --monthly" {
    mock_rtk_monthly
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    # 18.4M saved → Claude $5/M = $92.00
    [[ "$output" == *"2026-03"*'$92.00'* ]]
    # 23.9M saved → Claude = $119.50
    [[ "$output" == *"2026-04"*'$119.50'* ]]
    # Codex monthly is now separate (native SQLite telemetry, not RTK-based)
    # — not tested here since Codex DB is not mocked
}

@test "monthly total sums saved-token \$ value, not the rtk TOTAL row" {
    mock_rtk_monthly
    run bash "$SCRIPT"
    # 18.4M + 23.9M = 42.3M → Claude $5/M = $211.50 (computed from rows; TOTAL row ignored)
    [[ "$output" == *'$211.50'* ]]
}

@test "no monthly section when rtk has no monthly rows" {
    mock_rtk   # plain gain output, no YYYY-MM rows
    run bash "$SCRIPT"
    [[ "$output" != *"Monthly value"* ]]
}

@test "gain --json with CTX_STATS_JSON absent reports context-mode N/A and valid tools" {
    mock_rtk
    unset CTX_STATS_JSON
    run bash "$SCRIPT" --json
    [ "$status" -eq 0 ]
    # valid JSON
    echo "$output" | node -e 'JSON.parse(require("fs").readFileSync(0,"utf8"))'
    # context-mode N/A when absent
    echo "$output" | grep -q '"context-mode"'
    echo "$output" | grep -q '"saved": "N/A"'
    # tools object present
    echo "$output" | node -e '
        const j = JSON.parse(require("fs").readFileSync(0,"utf8"));
        if (!j.tools || !j.tools["context-mode"]) process.exit(1);
        if (!j.tools_list || !Array.isArray(j.tools_list)) process.exit(1);
        const ctx = j.tools["context-mode"];
        if (ctx.saved !== "N/A") process.exit(1);
    '
}

@test "gain --json with CTX_STATS_JSON present reports parsed tokens" {
    mock_rtk
    export CTX_STATS_JSON='{"total_size_kb": 400, "entry_count": 42}'
    run bash "$SCRIPT" --json
    [ "$status" -eq 0 ]
    # 400 KB → 400*1024/4 = 102400 tokens → 102.4K
    echo "$output" | node -e '
        const j = JSON.parse(require("fs").readFileSync(0,"utf8"));
        const ctx = j.tools["context-mode"];
        if (!ctx || ctx.saved === "N/A") { console.error("ctx N/A unexpected", ctx); process.exit(1); }
        if (ctx.saved_tokens <= 0) process.exit(1);
        if (!ctx.note.includes("entries")) process.exit(1);
    '
    unset CTX_STATS_JSON
}

@test "gain --json includes tools and total fields" {
    mock_rtk
    unset CTX_STATS_JSON
    run bash "$SCRIPT" --json
    [ "$status" -eq 0 ]
    echo "$output" | node -e '
        const j = JSON.parse(require("fs").readFileSync(0,"utf8"));
        if (!j.tools) process.exit(1);
        if (!j.total || typeof j.total.saved === "undefined") process.exit(1);
        if (!j.providers || !Array.isArray(j.providers)) process.exit(1);
    '
}
