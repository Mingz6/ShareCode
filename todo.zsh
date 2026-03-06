# todo.zsh - TODO management via Apple Reminders
# Loaded by ~/.zshrc
# Uses Apple Reminders as the single source of truth (syncs via iCloud)

# Configuration
TODO_CACHE_DIR="${TODO_CACHE_DIR:-${HOME}/.cache/todo}"
: ${TODO_CACHE_TTL:=3600}  # Cache TTL in seconds (1 hour, invalidated on write)
: ${TODO_DEBUG:=0}         # Set to 1 to enable debug logging
: ${TODO_LOCK_TIMEOUT:=300} # Lock timeout in seconds (5 min)

# Cache format: TSV (Tab-Separated Values)
# Scheduled:   date\tflag\tname\tlist\tnotes
# Unscheduled: flag\tname\tlist\tnotes
: ${TODO_FIELD_SEP:=$'\t'}

# ============================================
# Error Logging System
# ============================================

# Log error to file (silent unless DEBUG mode)
# Usage: _todo_log_error "context" "message" ["details"]
_todo_log_error() {
    local context="$1"
    local message="$2"
    local details="${3:-}"
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    local log_file="$TODO_CACHE_DIR/error.log"
    
    _todo_cache_init
    
    # Append to error log
    {
        echo "[$timestamp] [$context] $message"
        [[ -n "$details" ]] && echo "  Details: $details"
    } >> "$log_file"
    
    # Rotate log if > 100KB
    if [[ -f "$log_file" ]] && [[ $(stat -f %z "$log_file" 2>/dev/null || echo 0) -gt 102400 ]]; then
        mv "$log_file" "${log_file}.old"
    fi
    
    # Print to stderr in debug mode
    if [[ "$TODO_DEBUG" == "1" ]]; then
        echo "❌ [$context] $message" >&2
        [[ -n "$details" ]] && echo "   $details" >&2
    fi
}

# Log debug message (only in debug mode)
_todo_log_debug() {
    [[ "$TODO_DEBUG" != "1" ]] && return 0
    local message="$1"
    echo "🔍 $message" >&2
}

# ============================================
# Robust Lock Management (PID-based)
# ============================================

# Acquire a lock with PID tracking
# Usage: _todo_acquire_lock "lockname" [timeout_seconds]
# Returns: 0 on success, 1 if lock held by another active process
_todo_acquire_lock() {
    local lock_name="$1"
    local timeout="${2:-$TODO_LOCK_TIMEOUT}"
    local lock_file="$TODO_CACHE_DIR/.${lock_name}.lock"
    
    _todo_cache_init
    
    # Check if lock exists and is held by a living process
    if [[ -f "$lock_file" ]]; then
        local lock_pid=$(cat "$lock_file" 2>/dev/null)
        local lock_age=$(( $(date +%s) - $(stat -f %m "$lock_file" 2>/dev/null || echo 0) ))
        
        if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
            # Process is alive - check timeout
            if [[ $lock_age -lt $timeout ]]; then
                _todo_log_debug "Lock '$lock_name' held by PID $lock_pid (age: ${lock_age}s)"
                return 1  # Lock is valid
            fi
            # Lock timed out - process may be stuck
            _todo_log_error "lock" "Stale lock detected" "name=$lock_name pid=$lock_pid age=${lock_age}s"
        fi
        # Process is dead or lock timed out - safe to remove
        rm -f "$lock_file"
    fi
    
    # Acquire lock
    echo "$$" > "$lock_file"
    return 0
}

# Release a lock
# Usage: _todo_release_lock "lockname"
_todo_release_lock() {
    local lock_name="$1"
    local lock_file="$TODO_CACHE_DIR/.${lock_name}.lock"
    
    # Only remove if we own it
    if [[ -f "$lock_file" ]]; then
        local lock_pid=$(cat "$lock_file" 2>/dev/null)
        if [[ "$lock_pid" == "$$" ]]; then
            rm -f "$lock_file"
        fi
    fi
}

# Check if a lock is held (by any process)
_todo_is_locked() {
    local lock_name="$1"
    local lock_file="$TODO_CACHE_DIR/.${lock_name}.lock"
    
    if [[ -f "$lock_file" ]]; then
        local lock_pid=$(cat "$lock_file" 2>/dev/null)
        local lock_age=$(( $(date +%s) - $(stat -f %m "$lock_file" 2>/dev/null || echo 0) ))
        
        # Check if process is alive and within timeout
        if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null && [[ $lock_age -lt $TODO_LOCK_TIMEOUT ]]; then
            return 0  # Locked
        fi
    fi
    return 1  # Not locked
}

# ============================================
# Core Cache Functions (must be defined first)
# ============================================

# Ensure cache directory exists
_todo_cache_init() {
    [[ -d "$TODO_CACHE_DIR" ]] || mkdir -p "$TODO_CACHE_DIR"
}

# Get cached lists (refresh in background if stale)
# Lists rarely change, cache for 1 hour
_todo_get_lists_cached() {
    _todo_cache_init
    local lists_cache="$TODO_CACHE_DIR/lists.cache"
    local lists_ttl=3600  # 1 hour
    
    # Check if cache exists and is fresh
    if [[ -f "$lists_cache" ]]; then
        local cache_age=$(( $(date +%s) - $(stat -f %m "$lists_cache" 2>/dev/null || echo 0) ))
        if [[ $cache_age -lt $lists_ttl ]]; then
            cat "$lists_cache"
            return 0
        fi
    fi
    
    # Cache is stale or missing - fetch from AppleScript
    local lists
    local err_output
    err_output=$(mktemp)
    lists=$(osascript -e '
        tell application "Reminders"
            set listNames to name of every list
            set output to ""
            repeat with n in listNames
                set output to output & n & "\n"
            end repeat
            return output
        end tell
    ' 2>"$err_output")
    
    local exit_code=$?
    if [[ $exit_code -ne 0 ]] || [[ -z "$lists" ]]; then
        local err_msg=$(cat "$err_output" 2>/dev/null)
        rm -f "$err_output"
        _todo_log_error "get_lists" "AppleScript failed (exit=$exit_code)" "$err_msg"
        # Fallback to stale cache
        if [[ -f "$lists_cache" ]]; then
            cat "$lists_cache"
        fi
        return 1
    fi
    rm -f "$err_output"
    
    echo "$lists" > "$lists_cache"
    echo "$lists"
}

# ============================================
# Default List Detection
# ============================================

# Auto-detect default list if not set
# Priority: Personal → Reminders → 提醒 → first available
_todo_detect_default_list() {
    if [[ -n "${TODO_REMINDER_LIST:-}" ]]; then
        echo "$TODO_REMINDER_LIST"
        return
    fi
    
    # Use cached lists for instant response
    local lists=$(_todo_get_lists_cached)
    
    # Check common default names in order
    for name in "Personal" "Reminders" "提醒"; do
        if echo "$lists" | grep -qx "$name"; then
            echo "$name"
            return
        fi
    done
    
    # Fallback to first list
    echo "$lists" | head -1
}

# Lazy initialization of default list (cached after first call)
_todo_get_default_list() {
    if [[ -z "${_TODO_DEFAULT_LIST:-}" ]]; then
        _TODO_DEFAULT_LIST=$(_todo_detect_default_list)
    fi
    echo "$_TODO_DEFAULT_LIST"
}

# ============================================
# Flag Parsing (Industrial Standard)
# ============================================
# Parse explicit flags: -l/--list, -d/--due, -p/--priority, -n/--notes
# Sets variables: FLAG_LIST, FLAG_DUE, FLAG_PRIORITY, FLAG_NOTES, FLAG_REMAINING_ARGS
# Flags take precedence over positional inference

_todo_parse_flags() {
    # Reset flag variables
    FLAG_LIST=""
    FLAG_DUE=""
    FLAG_DUE_DAYS=""
    FLAG_DUE_ABSOLUTE=""
    FLAG_PRIORITY=""
    FLAG_NOTES=""
    FLAG_REMAINING_ARGS=()
    
    local args=("$@")
    local i=1  # zsh arrays are 1-indexed
    local n=${#args[@]}
    
    while [[ $i -le $n ]]; do
        local arg="${args[$i]}"
        case "$arg" in
            -l|--list)
                ((i++))
                [[ $i -le $n ]] && FLAG_LIST="${args[$i]}"
                ;;
            -d|--due)
                ((i++))
                if [[ $i -le $n ]]; then
                    local due_val="${args[$i]}"
                    FLAG_DUE="$due_val"
                    # Parse due value
                    case "$due_val" in
                        today|td)
                            FLAG_DUE_DAYS=0
                            ;;
                        tmr|tomorrow)
                            FLAG_DUE_DAYS=1
                            ;;
                        +[0-9]*)
                            FLAG_DUE_DAYS="${due_val#+}"
                            ;;
                        @[0-9]*)
                            local date_part="${due_val#@}"
                            if [[ "$date_part" == [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] ]]; then
                                FLAG_DUE_ABSOLUTE="$date_part"
                            elif [[ "$date_part" == [0-9][0-9]-[0-9][0-9] ]]; then
                                local current_year=$(date +%Y)
                                local target_date="${current_year}-${date_part}"
                                local today_date=$(date +%Y-%m-%d)
                                if [[ "$target_date" < "$today_date" ]]; then
                                    FLAG_DUE_ABSOLUTE="$((current_year + 1))-${date_part}"
                                else
                                    FLAG_DUE_ABSOLUTE="$target_date"
                                fi
                            fi
                            ;;
                        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
                            FLAG_DUE_ABSOLUTE="$due_val"
                            ;;
                    esac
                fi
                ;;
            -p|--priority)
                ((i++))
                if [[ $i -le $n ]]; then
                    local pri_val="${args[$i]}"
                    case "$pri_val" in
                        H|h|high|1) FLAG_PRIORITY=1 ;;
                        M|m|med|medium|5) FLAG_PRIORITY=5 ;;
                        L|l|low|9) FLAG_PRIORITY=9 ;;
                        *) FLAG_PRIORITY=0 ;;
                    esac
                fi
                ;;
            -n|--notes)
                ((i++))
                [[ $i -le $n ]] && FLAG_NOTES="${args[$i]}"
                ;;
            *)
                FLAG_REMAINING_ARGS+=("$arg")
                ;;
        esac
        ((i++))
    done
    return 0
}

# ============================================
# Async Write Queue (WAL - Write-Ahead Log)
# ============================================
# Format: timestamp|action|name|list|due_date|priority|status
# Actions: add, done, rm, edit
# Status: pending, processing, failed, success

# Add operation to pending queue
_todo_queue_add() {
    local action="$1"    # add, done, rm, edit
    local name="$2"
    local list="$3"
    local due_date="${4:-}"
    local priority="${5:-0}"
    local extra="${6:-}"  # For edit: new_name
    
    _todo_cache_init
    local queue_file="$TODO_CACHE_DIR/.pending"
    local timestamp=$(date +%s)
    
    echo "${timestamp}|${action}|${name}|${list}|${due_date}|${priority}|${extra}|pending" >> "$queue_file"
}

# Check for failed operations and warn user
_todo_check_failures() {
    local queue_file="$TODO_CACHE_DIR/.pending"
    [[ -f "$queue_file" ]] || return 0
    
    local failures=$(grep '|failed$' "$queue_file" 2>/dev/null)
    if [[ -n "$failures" ]]; then
        echo "⚠️  Some operations failed to sync with Apple Reminders:"
        echo "$failures" | while IFS='|' read -r ts action name list due pri extra status; do
            local time_str=$(date -r "$ts" "+%H:%M" 2>/dev/null || echo "??:??")
            case "$action" in
                add)  echo "   ❌ [$time_str] Add failed: $name" ;;
                done) echo "   ❌ [$time_str] Complete failed: $name" ;;
                rm)   echo "   ❌ [$time_str] Delete failed: $name" ;;
                edit) echo "   ❌ [$time_str] Edit failed: $name → $extra" ;;
            esac
        done
        echo ""
        echo "   Run 'todo retry' to retry, or 'todo clear-failed' to dismiss"
        echo ""
        return 1
    fi
    return 0
}

# Check for pending operations
_todo_has_pending() {
    local queue_file="$TODO_CACHE_DIR/.pending"
    [[ -f "$queue_file" ]] && grep -q '|pending$' "$queue_file" 2>/dev/null
}

# Process pending queue in background
_todo_process_queue() {
    local queue_file="$TODO_CACHE_DIR/.pending"
    
    # Try to acquire lock (PID-based)
    if ! _todo_acquire_lock "queue"; then
        _todo_log_debug "Queue already being processed"
        return 0
    fi
    
    # Ensure lock is released on exit (trap for this function scope)
    trap '_todo_release_lock "queue"' EXIT
    
    [[ -f "$queue_file" ]] || { trap - EXIT; _todo_release_lock "queue"; return 0; }
    grep -q '|pending$' "$queue_file" || { trap - EXIT; _todo_release_lock "queue"; return 0; }
    
    # Process each pending item
    local temp=$(mktemp)
    local err_output=$(mktemp)
    
    while IFS='|' read -r ts action name list due pri extra status; do
        if [[ "$status" == "pending" ]]; then
            local result=""
            local new_status="failed"
            local err_msg=""
            
            case "$action" in
                add)
                    if [[ -n "$due" ]]; then
                        local notes_escaped=$(echo "$extra" | sed 's/"/\\"/g')
                        if [[ -n "$extra" ]]; then
                            result=$(osascript -e "
                                tell application \"Reminders\"
                                    tell list \"$list\"
                                        set dueDate to current date
                                        set year of dueDate to $(echo "$due" | cut -d'-' -f1)
                                        set month of dueDate to $(echo "$due" | cut -d'-' -f2)
                                        set day of dueDate to $(echo "$due" | cut -d'-' -f3)
                                        make new reminder with properties {name:\"$name\", due date:dueDate, priority:$pri, body:\"$notes_escaped\"}
                                        return \"ok\"
                                    end tell
                                end tell
                            " 2>"$err_output")
                        else
                            result=$(osascript -e "
                                tell application \"Reminders\"
                                    tell list \"$list\"
                                        set dueDate to current date
                                        set year of dueDate to $(echo "$due" | cut -d'-' -f1)
                                        set month of dueDate to $(echo "$due" | cut -d'-' -f2)
                                        set day of dueDate to $(echo "$due" | cut -d'-' -f3)
                                        make new reminder with properties {name:\"$name\", due date:dueDate, priority:$pri}
                                        return \"ok\"
                                    end tell
                                end tell
                            " 2>"$err_output")
                        fi
                    fi
                    ;;
                done)
                    result=$(osascript -e "
                        tell application \"Reminders\"
                            repeat with l in lists
                                try
                                    set r to (first reminder of l whose name contains \"$name\" and completed is false)
                                    set completed of r to true
                                    return \"ok\"
                                end try
                            end repeat
                        end tell
                    " 2>"$err_output")
                    ;;
                rm)
                    result=$(osascript -e "
                        tell application \"Reminders\"
                            repeat with l in lists
                                try
                                    set r to (first reminder of l whose name contains \"$name\")
                                    delete r
                                    return \"ok\"
                                end try
                            end repeat
                        end tell
                    " 2>"$err_output")
                    ;;
                edit)
                    result=$(osascript -e "
                        tell application \"Reminders\"
                            repeat with l in lists
                                try
                                    set r to (first reminder of l whose name contains \"$name\" and completed is false)
                                    set name of r to \"$extra\"
                                    return \"ok\"
                                end try
                            end repeat
                        end tell
                    " 2>"$err_output")
                    ;;
            esac
            
            if [[ "$result" == *"ok"* ]]; then
                new_status="success"
            else
                # Log the error
                err_msg=$(cat "$err_output" 2>/dev/null)
                _todo_log_error "queue_$action" "AppleScript failed for: $name" "$err_msg"
            fi
            
            echo "${ts}|${action}|${name}|${list}|${due}|${pri}|${extra}|${new_status}" >> "$temp"
        else
            # Keep non-pending items as-is
            echo "${ts}|${action}|${name}|${list}|${due}|${pri}|${extra}|${status}" >> "$temp"
        fi
    done < "$queue_file"
    
    # Update queue file (remove successful, keep failed)
    grep -v '|success$' "$temp" > "$queue_file" 2>/dev/null || true
    rm -f "$temp" "$err_output"
    
    # Release lock and clear trap
    trap - EXIT
    _todo_release_lock "queue"
    
    # Trigger background refresh to sync cache with actual state
    { _todo_background_refresh & } &>/dev/null
    disown 2>/dev/null
}

# Retry failed operations
_todo_retry_failed() {
    local queue_file="$TODO_CACHE_DIR/.pending"
    [[ -f "$queue_file" ]] || return 0
    
    # Change failed back to pending
    sed -i '' 's/|failed$/|pending/' "$queue_file"
    echo "🔄 Retrying failed operations..."
    _todo_process_queue
}

# Clear failed operations
_todo_clear_failed() {
    local queue_file="$TODO_CACHE_DIR/.pending"
    [[ -f "$queue_file" ]] || return 0
    
    local temp=$(mktemp)
    grep -v '|failed$' "$queue_file" > "$temp" 2>/dev/null || true
    mv "$temp" "$queue_file"
    echo "✅ Cleared failed operations"
}

# Check if cache is valid (exists and not expired)
_todo_cache_valid() {
    local cache_file="$1"
    [[ -f "$cache_file" ]] || return 1
    local cache_age=$(( $(date +%s) - $(stat -f %m "$cache_file" 2>/dev/null || echo 0) ))
    [[ $cache_age -lt $TODO_CACHE_TTL ]]
}


# Invalidate cache (call after add/done/delete/edit)
_todo_cache_invalidate() {
    rm -f "$TODO_CACHE_DIR"/*.cache 2>/dev/null
}

# Write-through: Add entry to scheduled cache
# TSV format: date\tflag\tname\tlist\tnotes
_todo_cache_add_scheduled() {
    local date="$1"      # YYYY-MM-DD
    local priority="$2"  # --, H, M, L, F, etc.
    local title="$3"
    local list="$4"
    local notes="${5:---}"
    
    _todo_cache_init
    local cache_file="$TODO_CACHE_DIR/scheduled.cache"
    
    # Append using Tab separator and re-sort
    printf '%s\t%s\t%s\t%s\t%s\n' "$date" "$priority" "$title" "$list" "$notes" >> "$cache_file"
    sort -o "$cache_file" "$cache_file"
    
    # Update timestamp
    touch "$cache_file"
}

# Write-through: Remove entry from cache by search term (case-insensitive)
_todo_cache_remove() {
    local search="$1"
    local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
    local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
    
    # Remove first matching line from scheduled cache (case-insensitive)
    if [[ -f "$scheduled_cache" ]]; then
        local temp=$(mktemp)
        # Use awk with tolower() for case-insensitive matching
        awk -v search="$search" 'BEGIN{IGNORECASE=1} index($0, search) && !found {found=1; next} 1' "$scheduled_cache" > "$temp"
        mv "$temp" "$scheduled_cache"
        touch "$scheduled_cache"
    fi
    
    # Remove first matching line from unscheduled cache (case-insensitive)
    if [[ -f "$unscheduled_cache" ]]; then
        local temp=$(mktemp)
        awk -v search="$search" 'BEGIN{IGNORECASE=1} index($0, search) && !found {found=1; next} 1' "$unscheduled_cache" > "$temp"
        mv "$temp" "$unscheduled_cache"
        touch "$unscheduled_cache"
    fi
}

# Write-through: Update entry name in cache
_todo_cache_update_name() {
    local old_name="$1"
    local new_name="$2"
    local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
    local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
    
    # Update in scheduled cache (escape special chars for sed)
    if [[ -f "$scheduled_cache" ]]; then
        local old_escaped=$(printf '%s\n' "$old_name" | sed 's/[&/\]/\\&/g')
        local new_escaped=$(printf '%s\n' "$new_name" | sed 's/[&/\]/\\&/g')
        sed -i '' "s/${old_escaped}/${new_escaped}/" "$scheduled_cache"
        touch "$scheduled_cache"
    fi
    
    # Update in unscheduled cache
    if [[ -f "$unscheduled_cache" ]]; then
        sed -i '' "s|${old_name}|${new_name}|" "$unscheduled_cache"
        touch "$unscheduled_cache"
    fi
}

# Get cache last updated timestamp (human readable)
_todo_cache_timestamp() {
    local cache_file="$TODO_CACHE_DIR/scheduled.cache"
    if [[ -f "$cache_file" ]]; then
        stat -f "%Sm" -t "%Y-%m-%d %H:%M" "$cache_file" 2>/dev/null
    else
        echo "never"
    fi
}

# Check if background refresh is running (using PID-based lock)
_todo_is_refreshing() {
    _todo_is_locked "refreshing"
}

# Check if cache exists and has data
_todo_has_cache() {
    local cache_file="$TODO_CACHE_DIR/scheduled.cache"
    [[ -s "$cache_file" ]]
}

# Background refresh - fetch from Apple Reminders and update cache silently
# Single query for both scheduled and unscheduled to minimize API calls
_todo_background_refresh() {
    _todo_cache_init
    local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
    local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
    
    # Try to acquire lock (PID-based)
    if ! _todo_acquire_lock "refreshing" 120; then
        _todo_log_debug "Refresh already in progress"
        return 0
    fi
    
    # Ensure lock is released on exit
    trap '_todo_release_lock "refreshing"' EXIT
    
    # Record cache modification time before refresh
    local cache_mtime_before=0
    [[ -f "$scheduled_cache" ]] && cache_mtime_before=$(stat -f %m "$scheduled_cache" 2>/dev/null || echo 0)
    
    # Single query for ALL reminders - outputs both scheduled and unscheduled
    # Uses Tab separator for TSV format
    local result
    local err_output=$(mktemp)
    result=$(osascript -e 'tell application "Reminders"
        set scheduledOutput to ""
        set unscheduledOutput to ""
        repeat with aList in lists
            set listName to name of aList
            repeat with r in (reminders of aList whose completed is false)
                set rName to name of r
                set rDueDate to due date of r
                set rPriority to priority of r
                set rFlagged to flagged of r
                
                -- Format priority & flag
                set priStr to ""
                if rFlagged then set priStr to priStr & "F"
                if rPriority ≤ 4 and rPriority > 0 then
                    set priStr to priStr & "H"
                else if rPriority is 5 then
                    set priStr to priStr & "M"
                else if rPriority > 5 then
                    set priStr to priStr & "L"
                end if
                if priStr is "" then set priStr to "--"
                
                if rDueDate is not missing value then
                    -- Scheduled: has due date (TSV: date\tflag\tname\tlist\tnotes)
                    set m to (month of rDueDate as integer)
                    set d to (day of rDueDate)
                    set y to (year of rDueDate)
                    if m < 10 then set m to "0" & m
                    if d < 10 then set d to "0" & d
                    set dateStr to (y as string) & "-" & m & "-" & d
                    set scheduledOutput to scheduledOutput & dateStr & tab & priStr & tab & rName & tab & listName & tab & "--" & linefeed
                else
                    -- Unscheduled: no due date (TSV: flag\tname\tlist\tnotes)
                    set unscheduledOutput to unscheduledOutput & priStr & tab & rName & tab & listName & tab & "--" & linefeed
                end if
            end repeat
        end repeat
        return "===SCHEDULED===" & linefeed & scheduledOutput & "===UNSCHEDULED===" & linefeed & unscheduledOutput
    end tell' 2>"$err_output")
    
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        local err_msg=$(cat "$err_output" 2>/dev/null)
        rm -f "$err_output"
        _todo_log_error "background_refresh" "AppleScript failed (exit=$exit_code)" "$err_msg"
        trap - EXIT
        _todo_release_lock "refreshing"
        return 1
    fi
    rm -f "$err_output"
    
    # Parse and save to separate cache files
    # But only if cache wasn't modified during refresh (write-through protection)
    if [[ -n "$result" ]]; then
        local cache_mtime_after=0
        [[ -f "$scheduled_cache" ]] && cache_mtime_after=$(stat -f %m "$scheduled_cache" 2>/dev/null || echo 0)
        
        if [[ "$cache_mtime_after" -le "$cache_mtime_before" ]]; then
            # Cache wasn't modified during refresh, safe to update
            echo "$result" | sed -n '/===SCHEDULED===/,/===UNSCHEDULED===/p' | grep -v "^===" | sort > "$scheduled_cache"
            echo "$result" | sed -n '/===UNSCHEDULED===/,$p' | grep -v "^===" > "$unscheduled_cache"
        fi
        # else: cache was modified by write-through, skip overwriting
    fi
    
    # Release lock and clear trap
    trap - EXIT
    _todo_release_lock "refreshing"
}

# ============================================
# Helper Functions
# ============================================

# Calculate display width of a string (CJK chars count as 2)
_display_width() {
    local str="$1"
    local width=0
    local i=0
    while [[ $i -lt ${#str} ]]; do
        local char="${str:$i:1}"
        local codepoint=$(printf '%d' "'$char" 2>/dev/null || echo 0)
        # CJK ranges
        if [[ $codepoint -ge 19968 && $codepoint -le 40959 ]] || \
           [[ $codepoint -ge 13312 && $codepoint -le 19903 ]] || \
           [[ $codepoint -ge 12288 && $codepoint -le 12351 ]]; then
            ((width += 2))
        else
            ((width += 1))
        fi
        ((i++))
    done
    echo $width
}

# Pad string to target display width
_pad_to_width() {
    local str="$1"
    local target_width="$2"
    local current_width=$(_display_width "$str")
    local padding=$((target_width - current_width))
    printf "%s" "$str"
    if [[ $padding -gt 0 ]]; then
        printf "%${padding}s" ""
    fi
}

# Get character display width (CJK = 2, others = 1)
_char_width() {
    local char="$1"
    local codepoint=$(printf '%d' "'$char" 2>/dev/null || echo 0)
    # CJK Unified Ideographs and common CJK ranges
    if [[ $codepoint -ge 19968 && $codepoint -le 40959 ]] || \
       [[ $codepoint -ge 13312 && $codepoint -le 19903 ]] || \
       [[ $codepoint -ge 131072 && $codepoint -le 173791 ]] || \
       [[ $codepoint -ge 12288 && $codepoint -le 12351 ]] || \
       [[ $codepoint -ge 65280 && $codepoint -le 65519 ]]; then
        echo 2
    else
        echo 1
    fi
}

# ============================================
# Apple Reminders Core Functions (Async)
# ============================================

# Add a reminder with due date (relative days) - ASYNC
# Priority: 0=none, 1=high, 5=medium, 9=low
_reminder_add_with_date() {
    local title="$1"
    local days="${2:-7}"  # Default 7 days from now
    local list="${3:-$(_todo_get_default_list)}"
    local priority="${4:-0}"  # 0=none, 1=high, 5=medium, 9=low
    local notes="${5:-}"  # Optional notes/body
    
    # Calculate due date
    local due_date=$(date -v+${days}d +%Y-%m-%d)
    local pri_str="--"
    case "$priority" in
        1|2|3|4) pri_str="H" ;;
        5) pri_str="M" ;;
        6|7|8|9) pri_str="L" ;;
    esac
    
    # 1. Update cache immediately (instant feedback)
    _todo_cache_add_scheduled "$due_date" "$pri_str" "$title" "$list" "$notes"
    
    # 2. Queue for async processing (notes in extra field)
    _todo_queue_add "add" "$title" "$list" "$due_date" "$priority" "$notes"
    
    # 3. Process queue in background
    { _todo_process_queue & } &>/dev/null
    disown 2>/dev/null
    
    return 0
}

# Add a reminder with absolute date (YYYY-MM-DD) - ASYNC
# Priority: 0=none, 1=high, 5=medium, 9=low
_reminder_add_with_absolute_date() {
    local title="$1"
    local date_str="$2"  # Format: YYYY-MM-DD
    local list="${3:-$(_todo_get_default_list)}"
    local priority="${4:-0}"  # 0=none, 1=high, 5=medium, 9=low
    local notes="${5:-}"  # Optional notes/body
    
    local pri_str="--"
    case "$priority" in
        1|2|3|4) pri_str="H" ;;
        5) pri_str="M" ;;
        6|7|8|9) pri_str="L" ;;
    esac
    
    # 1. Update cache immediately
    _todo_cache_add_scheduled "$date_str" "$pri_str" "$title" "$list" "$notes"
    
    # 2. Queue for async processing (notes in extra field)
    _todo_queue_add "add" "$title" "$list" "$date_str" "$priority" "$notes"
    
    # 3. Process queue in background
    { _todo_process_queue & } &>/dev/null
    disown 2>/dev/null
    
    return 0
}

# Mark a reminder as complete - ASYNC
_reminder_complete() {
    local search="$1"
    local list="${2:-}"
    
    # 1. Find the matching item in cache and remove it
    local found_name=""
    local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
    local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
    
    # Search in scheduled cache (TSV: date\tflag\tname\tlist\tnotes)
    if [[ -f "$scheduled_cache" ]]; then
        local match=$(grep -i "$search" "$scheduled_cache" | head -1)
        if [[ -n "$match" ]]; then
            found_name=$(echo "$match" | cut -f3)
        fi
    fi
    
    # Search in unscheduled cache if not found (TSV: flag\tname\tlist\tnotes)
    if [[ -z "$found_name" && -f "$unscheduled_cache" ]]; then
        local match=$(grep -i "$search" "$unscheduled_cache" | head -1)
        if [[ -n "$match" ]]; then
            found_name=$(echo "$match" | cut -f2)
        fi
    fi
    
    if [[ -z "$found_name" ]]; then
        return 1  # Not found
    fi
    
    # 2. Remove from cache immediately
    _todo_cache_remove "$found_name"
    
    # 3. Queue for async processing
    _todo_queue_add "done" "$found_name" "$list"
    
    # 4. Process queue in background
    { _todo_process_queue & } &>/dev/null
    disown 2>/dev/null
    
    echo "$found_name"
}

# Find a reminder (returns name and list, doesn't delete)
_reminder_find() {
    local search="$1"
    local list="$2"
    
    # Search in cache for instant response
    local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
    local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
    
    # Search scheduled cache (TSV: date\tflag\tname\tlist\tnotes)
    if [[ -f "$scheduled_cache" ]]; then
        local match
        if [[ -n "$list" ]]; then
            # Filter by list (field 4)
            match=$(awk -F'\t' -v search="$search" -v lst="$list" \
                'BEGIN{IGNORECASE=1} index($0,search) && $4==lst {print; exit}' "$scheduled_cache")
        else
            match=$(grep -i "$search" "$scheduled_cache" | head -1)
        fi
        if [[ -n "$match" ]]; then
            local name=$(echo "$match" | cut -f3)
            local found_list=$(echo "$match" | cut -f4)
            echo "${name}${TODO_FIELD_SEP}${found_list}"
            return 0
        fi
    fi
    
    # Search unscheduled cache (TSV: flag\tname\tlist\tnotes)
    if [[ -f "$unscheduled_cache" ]]; then
        local match
        if [[ -n "$list" ]]; then
            # Filter by list (field 3)
            match=$(awk -F'\t' -v search="$search" -v lst="$list" \
                'BEGIN{IGNORECASE=1} index($0,search) && $3==lst {print; exit}' "$unscheduled_cache")
        else
            match=$(grep -i "$search" "$unscheduled_cache" | head -1)
        fi
        if [[ -n "$match" ]]; then
            local found_list=$(echo "$match" | cut -f3)
            local name=$(echo "$match" | cut -f2)
            echo "${name}${TODO_FIELD_SEP}${found_list}"
            return 0
        fi
    fi
    
    return 1  # Not found
}

# Delete a reminder - ASYNC
_reminder_delete() {
    local search="$1"
    local list="${2:-}"
    
    # 1. Find the matching item in cache
    local found_name=""
    local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
    local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
    
    # Search in scheduled cache (TSV: date\tflag\tname\tlist\tnotes)
    if [[ -f "$scheduled_cache" ]]; then
        local match=$(grep -i "$search" "$scheduled_cache" | head -1)
        if [[ -n "$match" ]]; then
            found_name=$(echo "$match" | cut -f3)
        fi
    fi
    
    # Search in unscheduled cache if not found (TSV: flag\tname\tlist\tnotes)
    if [[ -z "$found_name" && -f "$unscheduled_cache" ]]; then
        local match=$(grep -i "$search" "$unscheduled_cache" | head -1)
        if [[ -n "$match" ]]; then
            found_name=$(echo "$match" | cut -f2)
        fi
    fi
    
    if [[ -z "$found_name" ]]; then
        return 1  # Not found
    fi
    
    # 2. Remove from cache immediately
    _todo_cache_remove "$found_name"
    
    # 3. Queue for async processing
    _todo_queue_add "rm" "$found_name" "$list"
    
    # 4. Process queue in background
    { _todo_process_queue & } &>/dev/null
    disown 2>/dev/null
    
    echo "$found_name"
}

# Edit a reminder's name - ASYNC
_reminder_edit() {
    local search="$1"
    local new_name="$2"
    local list="${3:-}"
    
    # 1. Find the matching item in cache
    local found_name=""
    local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
    local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
    
    # Search in scheduled cache (TSV: date\tflag\tname\tlist\tnotes)
    if [[ -f "$scheduled_cache" ]]; then
        local match=$(grep -i "$search" "$scheduled_cache" | head -1)
        if [[ -n "$match" ]]; then
            found_name=$(echo "$match" | cut -f3)
        fi
    fi
    
    # Search in unscheduled cache if not found (TSV: flag\tname\tlist\tnotes)
    if [[ -z "$found_name" && -f "$unscheduled_cache" ]]; then
        local match=$(grep -i "$search" "$unscheduled_cache" | head -1)
        if [[ -n "$match" ]]; then
            found_name=$(echo "$match" | cut -f2)
        fi
    fi
    
    if [[ -z "$found_name" ]]; then
        return 1  # Not found
    fi
    
    # 2. Update cache immediately
    _todo_cache_update_name "$found_name" "$new_name"
    
    # 3. Queue for async processing
    _todo_queue_add "edit" "$found_name" "$list" "" "0" "$new_name"
    
    # 4. Process queue in background
    { _todo_process_queue & } &>/dev/null
    disown 2>/dev/null
    
    echo "$found_name"
}

# List reminders (with optional filter)
_reminder_list() {
    local list="${1:-$(_todo_get_default_list)}"
    local filter="${2:-}"
    local show_completed="${3:-false}"
    
    osascript -e "
        tell application \"Reminders\"
            tell list \"$list\"
                set output to \"\"
                repeat with r in reminders
                    set rName to name of r
                    set rCompleted to completed of r
                    set rDueDate to due date of r
                    set rNotes to body of r
                    set rPriority to priority of r
                    set rFlagged to flagged of r
                    
                    -- Apply filter if provided
                    if \"$filter\" is \"\" or rName contains \"$filter\" then
                        if rCompleted is false then
                            -- Format date
                            if rDueDate is not missing value then
                                set m to (month of rDueDate as integer)
                                set d to (day of rDueDate)
                                set y to (year of rDueDate)
                                if m < 10 then set m to \"0\" & m
                                if d < 10 then set d to \"0\" & d
                                set dateStr to (y as string) & \"-\" & m & \"-\" & d
                            else
                                set dateStr to \"--\"
                            end if
                            
                            -- Format priority & flag (0=none, 1-4=high, 5=medium, 6-9=low)
                            set priStr to \"\"
                            if rFlagged then set priStr to priStr & \"F\"
                            if rPriority ≤ 4 and rPriority > 0 then
                                set priStr to priStr & \"H\"
                            else if rPriority is 5 then
                                set priStr to priStr & \"M\"
                            else if rPriority > 5 then
                                set priStr to priStr & \"L\"
                            end if
                            if priStr is \"\" then set priStr to \"--\"
                            
                            -- Format notes (first line only, truncate)
                            if rNotes is not missing value and rNotes is not \"\" then
                                set noteLines to paragraphs of rNotes
                                if (count of noteLines) > 0 then
                                    set noteStr to item 1 of noteLines
                                    if length of noteStr > 25 then
                                        set noteStr to (text 1 thru 22 of noteStr) & \"...\"
                                    end if
                                else
                                    set noteStr to \"\"
                                end if
                            else
                                set noteStr to \"--\"
                            end if
                            
                            set output to output & dateStr & \"||\" & priStr & \"||\" & rName & \"||\" & noteStr & \"\n\"
                        else if \"$show_completed\" is \"true\" then
                            set output to output & \"[done]||--||\" & rName & \"||\n\"
                        end if
                    end if
                end repeat
                return output
            end tell
        end tell
    " 2>/dev/null
}

# List reminders as formatted table
_reminder_table() {
    local list="${1:-$(_todo_get_default_list)}"
    local filter="${2:-}"
    local show_completed="${3:-false}"
    
    # Print header
    printf "\033[1;36m%-12s  %-4s  %-32s  %s\033[0m\n" "Due Date" "Flag" "Task" "Notes"
    printf "\033[36m────────────  ────  ────────────────────────────────  ─────────────────────────\033[0m\n"
    
    # Get items
    local items=$(_reminder_list "$list" "$filter" "$show_completed")
    
    if [[ -z "$items" ]]; then
        printf "%-12s  %-4s  %-32s  %s\n" "" "" "✨ All done!" ""
        return
    fi
    
    # Parse and format each line
    echo "$items" | while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        
        # Split by ||
        local date_part=$(echo "$line" | cut -d'|' -f1)
        local flag_part=$(echo "$line" | cut -d'|' -f3)
        local task_part=$(echo "$line" | cut -d'|' -f5)
        local note_part=$(echo "$line" | cut -d'|' -f7)
        
        # Truncate task to fit display width of 32
        local task_display=""
        local task_width=0
        local max_width=32
        local i=0
        while [[ $i -lt ${#task_part} ]]; do
            local char="${task_part:$i:1}"
            local char_width=$(_char_width "$char")
            
            if ((task_width + char_width > max_width - 3)); then
                task_display="${task_display}..."
                task_width=$((task_width + 3))
                break
            fi
            task_display="${task_display}${char}"
            ((task_width += char_width))
            ((i++))
        done
        
        # Pad with spaces to reach display width of 32
        local padding=$((max_width - task_width))
        [[ $padding -lt 0 ]] && padding=0
        local spaces=$(printf '%*s' "$padding" '')
        task_display="${task_display}${spaces}"
        
        # Color for flag/priority
        local flag_color=""
        local reset="\033[0m"
        if [[ "$flag_part" == *"H"* ]]; then
            flag_color="\033[1;31m"  # Bold red for high
        elif [[ "$flag_part" == *"M"* ]]; then
            flag_color="\033[1;33m"  # Bold yellow for medium
        elif [[ "$flag_part" == *"L"* ]]; then
            flag_color="\033[34m"    # Blue for low
        elif [[ "$flag_part" == *"F"* ]]; then
            flag_color="\033[35m"    # Magenta for flagged only
        fi
        
        # Print with flag color
        printf "%-12s  ${flag_color}%-4s${reset}  %s  %s\n" "$date_part" "$flag_part" "$task_display" "$note_part"
    done
}

# List scheduled reminders across all lists (with due date) - with caching
# Uses Stale-While-Revalidate: always return cache immediately, refresh in background
_reminder_scheduled() {
    _todo_cache_init
    local cache_file="$TODO_CACHE_DIR/scheduled.cache"
    
    # ALWAYS return cache if it exists (even if stale) - Stale-While-Revalidate
    if [[ -s "$cache_file" ]]; then
        cat "$cache_file"
        
        # Trigger background refresh if cache is stale (non-blocking)
        if ! _todo_cache_valid "$cache_file"; then
            if ! _todo_is_refreshing; then
                { _todo_background_refresh & } &>/dev/null
                disown 2>/dev/null
            fi
        fi
        return 0
    fi
    
    # No cache at all - must fetch synchronously (first run only)
    # But this should rarely happen since todo() checks _todo_has_cache first
    local result
    local err_output=$(mktemp)
    result=$(osascript -e 'tell application "Reminders"
        set output to ""
        repeat with aList in lists
            set listName to name of aList
            repeat with r in (reminders of aList whose completed is false)
                set rDueDate to due date of r
                if rDueDate is not missing value then
                    set rName to name of r
                    set rPriority to priority of r
                    set rFlagged to flagged of r
                    
                    set m to (month of rDueDate as integer)
                    set d to (day of rDueDate)
                    set y to (year of rDueDate)
                    if m < 10 then set m to "0" & m
                    if d < 10 then set d to "0" & d
                    set dateStr to (y as string) & "-" & m & "-" & d
                    
                    set priStr to ""
                    if rFlagged then set priStr to priStr & "F"
                    if rPriority ≤ 4 and rPriority > 0 then
                        set priStr to priStr & "H"
                    else if rPriority is 5 then
                        set priStr to priStr & "M"
                    else if rPriority > 5 then
                        set priStr to priStr & "L"
                    end if
                    if priStr is "" then set priStr to "--"
                    
                    set output to output & dateStr & tab & priStr & tab & rName & tab & listName & tab & "--" & linefeed
                end if
            end repeat
        end repeat
        return output
    end tell' 2>"$err_output")
    
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        local err_msg=$(cat "$err_output" 2>/dev/null)
        rm -f "$err_output"
        _todo_log_error "reminder_scheduled" "AppleScript failed (exit=$exit_code)" "$err_msg"
        rm -f "$cache_file" 2>/dev/null
        return 1
    fi
    rm -f "$err_output"
    
    # Only cache if we got a result
    if [[ -n "$result" ]]; then
        echo "$result" | sort | tee "$cache_file"
    else
        # Return empty but don't cache it
        rm -f "$cache_file" 2>/dev/null
    fi
}

# List reminders WITHOUT due date (inbox/unscheduled) - with caching
# Uses Stale-While-Revalidate: always return cache immediately, refresh in background
_reminder_unscheduled() {
    _todo_cache_init
    local cache_file="$TODO_CACHE_DIR/unscheduled.cache"
    
    # ALWAYS return cache if it exists (even if stale) - Stale-While-Revalidate
    if [[ -s "$cache_file" ]]; then
        cat "$cache_file"
        
        # Trigger background refresh if cache is stale (non-blocking)
        if ! _todo_cache_valid "$cache_file"; then
            if ! _todo_is_refreshing; then
                { _todo_background_refresh & } &>/dev/null
                disown 2>/dev/null
            fi
        fi
        return 0
    fi
    
    # No cache at all - must fetch synchronously (first run only)
    local result
    result=$(osascript -e '
        tell application "Reminders"
            set output to ""
            set allLists to every list
            repeat with aList in allLists
                set listName to name of aList
                set incompleteReminders to (reminders of aList whose completed is false)
                repeat with r in incompleteReminders
                    set rDueDate to due date of r
                    if rDueDate is missing value then
                        set rName to name of r
                        set rPriority to priority of r
                        set rFlagged to flagged of r
                        
                        -- Format priority & flag
                        set priStr to ""
                        if rFlagged then set priStr to priStr & "F"
                        if rPriority ≤ 4 and rPriority > 0 then
                            set priStr to priStr & "H"
                        else if rPriority is 5 then
                            set priStr to priStr & "M"
                        else if rPriority > 5 then
                            set priStr to priStr & "L"
                        end if
                        if priStr is "" then set priStr to "--"
                        
                        set output to output & priStr & tab & rName & tab & listName & tab & "--" & linefeed
                    end if
                end repeat
            end repeat
            return output
        end tell
    ' 2>/dev/null)
    
    # Only cache if we got a result
    if [[ -n "$result" ]]; then
        echo "$result" | tee "$cache_file"
    else
        rm -f "$cache_file" 2>/dev/null
    fi
}

# Display unscheduled tasks table
_reminder_unscheduled_table() {
    local limit="${1:-0}"
    
    printf "\033[1;36m%-4s  %-12s  %s\033[0m\n" "Flag" "List" "Task"
    printf "\033[36m────  ────────────  ────────────────────────────────────────────────────\033[0m\n"
    
    local items=$(_reminder_unscheduled)
    
    if [[ -z "$items" ]]; then
        printf "%-4s  %-12s  %s\n" "" "" "✨ All tasks have due dates!"
        return
    fi
    
    local line_count=0
    echo "$items" | while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if [[ $limit -gt 0 && $line_count -ge $limit ]]; then
            break
        fi
        ((line_count++))
        
        # TSV format: flag\tname\tlist\tnotes
        local flag_part=$(echo "$line" | cut -f1)
        local task_part=$(echo "$line" | cut -f2)
        local list_part=$(echo "$line" | cut -f3)
        
        # Pad list name to width 12 (CJK-aware)
        local list_display=""
        local list_width=$(_display_width "$list_part")
        if [[ $list_width -gt 12 ]]; then
            # Truncate
            local i=0
            local w=0
            while [[ $i -lt ${#list_part} && $w -lt 9 ]]; do
                local char="${list_part:$i:1}"
                local cw=$(_char_width "$char")
                ((w + cw > 9)) && break
                list_display="${list_display}${char}"
                ((w += cw))
                ((i++))
            done
            list_display="${list_display}..."
            list_width=$((w + 3))
        else
            list_display="$list_part"
        fi
        # Pad to 12
        local padding=$((12 - list_width))
        [[ $padding -lt 0 ]] && padding=0
        list_display="${list_display}$(printf '%*s' "$padding" '')"
        
        # Color for flag
        local flag_color=""
        local reset="\033[0m"
        if [[ "$flag_part" == *"H"* ]]; then
            flag_color="\033[1;31m"
        elif [[ "$flag_part" == *"M"* ]]; then
            flag_color="\033[1;33m"
        elif [[ "$flag_part" == *"L"* ]]; then
            flag_color="\033[34m"
        fi
        
        printf "${flag_color}%-4s${reset}  %s  %s\n" "$flag_part" "$list_display" "$task_part"
    done
}

# Count unscheduled reminders (use cache if available)
_reminder_unscheduled_count() {
    _todo_cache_init
    local cache_file="$TODO_CACHE_DIR/unscheduled.cache"
    
    if [[ -s "$cache_file" ]]; then
        # Count non-empty lines in cache
        grep -c '.' "$cache_file" 2>/dev/null || echo 0
    else
        # Fallback to AppleScript if no cache
        osascript -e '
            tell application "Reminders"
                set count_ to 0
                repeat with aList in lists
                    set incompleteReminders to (reminders of aList whose completed is false)
                    repeat with r in incompleteReminders
                        if due date of r is missing value then
                            set count_ to count_ + 1
                        end if
                    end repeat
                end repeat
                return count_
            end tell
        ' 2>/dev/null
    fi
}

# Count scheduled reminders
_reminder_scheduled_count() {
    # Use cache if available, otherwise count from fresh query
    _todo_cache_init
    local cache_file="$TODO_CACHE_DIR/scheduled.cache"
    
    if [[ -s "$cache_file" ]]; then
        # Count non-empty lines in cache
        grep -c '.' "$cache_file" 2>/dev/null || echo 0
    else
        # Cache miss - trigger a cache refresh and count
        _reminder_scheduled | grep -c '.' 2>/dev/null || echo 0
    fi
}

# Display scheduled table
_reminder_scheduled_table() {
    local limit="${1:-0}"  # 0 means no limit
    
    # Print header
    printf "\033[1;36m%-12s  %-4s  %-12s  %-28s  %s\033[0m\n" "Due Date" "Flag" "List" "Task" "Notes"
    printf "\033[36m────────────  ────  ────────────  ────────────────────────────  ────────────────────────────────────────\033[0m\n"
    
    # Get items
    local items=$(_reminder_scheduled)
    
    if [[ -z "$items" ]]; then
        printf "%-12s  %-4s  %-28s  %-12s  %s\n" "" "" "✨ All done!" "" ""
        return
    fi
    
    local line_count=0
    
    # Parse and format each line
    echo "$items" | while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        
        # Check limit
        if [[ $limit -gt 0 && $line_count -ge $limit ]]; then
            break
        fi
        ((line_count++))
        
        # Split by Tab (TSV format: date\tflag\tname\tlist\tnotes)
        local date_part=$(echo "$line" | cut -f1)
        local flag_part=$(echo "$line" | cut -f2)
        local task_part=$(echo "$line" | cut -f3)
        local list_part=$(echo "$line" | cut -f4)
        local note_part=$(echo "$line" | cut -f5)
        
        # Truncate and pad task to width 28
        local task_display=""
        local task_width=0
        local max_width=28
        local i=0
        while [[ $i -lt ${#task_part} ]]; do
            local char="${task_part:$i:1}"
            local char_width=$(_char_width "$char")
            if ((task_width + char_width > max_width - 3)); then
                task_display="${task_display}..."
                task_width=$((task_width + 3))
                break
            fi
            task_display="${task_display}${char}"
            ((task_width += char_width))
            ((i++))
        done
        local padding=$((max_width - task_width))
        [[ $padding -lt 0 ]] && padding=0
        task_display="${task_display}$(printf '%*s' "$padding" '')"
        
        # Truncate list name
        if [[ ${#list_part} -gt 12 ]]; then
            list_part="${list_part:0:9}..."
        fi
        
        # Color for flag/priority
        local flag_color=""
        local reset="\033[0m"
        if [[ "$flag_part" == *"H"* ]]; then
            flag_color="\033[1;31m"
        elif [[ "$flag_part" == *"M"* ]]; then
            flag_color="\033[1;33m"
        elif [[ "$flag_part" == *"L"* ]]; then
            flag_color="\033[34m"
        elif [[ "$flag_part" == *"F"* ]]; then
            flag_color="\033[35m"
        fi
        
        # Color for overdue dates
        local date_color=""
        local today=$(date +%Y-%m-%d)
        if [[ "$date_part" < "$today" ]]; then
            date_color="\033[1;31m"  # Red for overdue
        elif [[ "$date_part" == "$today" ]]; then
            date_color="\033[1;33m"  # Yellow for today
        fi
        
        printf "${date_color}%-12s${reset}  ${flag_color}%-4s${reset}  %-12s  %s  %s\n" \
            "$date_part" "$flag_part" "$list_part" "$task_display" "$note_part"
    done
}

# Count pending reminders
_reminder_count() {
    local list="${1:-$(_todo_get_default_list)}"
    local filter="${2:-}"
    
    osascript -e "
        tell application \"Reminders\"
            tell list \"$list\"
                if \"$filter\" is \"\" then
                    return count of (reminders whose completed is false)
                else
                    return count of (reminders whose completed is false and name contains \"$filter\")
                end if
            end tell
        end tell
    " 2>/dev/null
}

# Get all reminder lists
_reminder_lists() {
    # Use cached lists for instant response
    _todo_get_lists_cached
}

# Match a keyword to a list name (case-insensitive, partial match)
# Returns the full list name if unique match found, empty otherwise
# Now uses cached lists for instant response
_reminder_match_list() {
    local keyword="$1"
    [[ -z "$keyword" ]] && return 0
    
    local keyword_lower=$(echo "$keyword" | tr '[:upper:]' '[:lower:]')
    local match_count=0
    local matched_name=""
    
    local lists=$(_todo_get_lists_cached)
    while IFS= read -r list_name; do
        [[ -z "$list_name" ]] && continue
        local list_lower=$(echo "$list_name" | tr '[:upper:]' '[:lower:]')
        # Check if keyword matches any part of the list name
        if [[ "$list_lower" == *"$keyword_lower"* ]]; then
            ((match_count++))
            matched_name="$list_name"
        fi
    done <<< "$lists"
    
    # Return only if exactly one match
    if [[ $match_count -eq 1 ]]; then
        echo "$matched_name"
    fi
}

# ============================================
# Main TODO Function
# ============================================

todo() {
    local cmd="${1:-}"
    shift 2>/dev/null || true

    # Check for failed operations first
    _todo_check_failures

    case "$cmd" in
        "")
            # Check cache status
            if ! _todo_has_cache; then
                # No cache exists
                if _todo_is_refreshing; then
                    echo "⏳ Syncing with Apple Reminders..."
                    echo "   Please try again in ~1 minute."
                else
                    echo "📡 First run - syncing with Apple Reminders in background..."
                    echo "   Please try again in ~1 minute."
                    # Start background refresh
                    { _todo_background_refresh & } &>/dev/null
                    disown 2>/dev/null
                fi
                return 0
            fi
            
            # Show scheduled reminders (with due date) across all lists
            local limit=6
            local timestamp=$(_todo_cache_timestamp)
            local sync_indicator=""
            if _todo_has_pending; then
                sync_indicator=" 🔄"
            fi
            echo "📅 Scheduled (Updated: $timestamp)$sync_indicator"
            echo ""
            _reminder_scheduled_table "$limit"
            echo ""
            local count=$(_reminder_scheduled_count)
            if [[ $count -gt $limit ]]; then
                echo "📊 Showing $limit of $count (use 'todo all' for full list)"
            else
                echo "📊 $count scheduled"
            fi
            
            # Background refresh after display (silent, non-blocking) - only if not already running
            if ! _todo_is_refreshing; then
                { _todo_background_refresh & } &>/dev/null
                disown 2>/dev/null
            fi
            ;;
        
        # Generic add (supports flags and modifiers like the * case)
        add|a)
            if [[ -z "$*" ]]; then
                echo "❌ Usage: todo add <item> [modifiers]"
                echo "   Modifiers: today, tmr, +N, @date, :H, :M, :L"
                echo "   Flags: -l <list>, -d <due>, -p <priority>, -n <notes>"
                return 1
            fi
            
            # Parse flags
            _todo_parse_flags "$@"
            
            # Process remaining args for positional modifiers
            local args=("${FLAG_REMAINING_ARGS[@]}")
            local days=7
            local absolute_date=""
            local priority=0
            local notes=""
            local target_list=""
            local new_args=()
            
            # Apply flag values
            [[ -n "$FLAG_DUE_DAYS" ]] && days="$FLAG_DUE_DAYS"
            [[ -n "$FLAG_DUE_ABSOLUTE" ]] && absolute_date="$FLAG_DUE_ABSOLUTE"
            [[ -n "$FLAG_PRIORITY" ]] && priority="$FLAG_PRIORITY"
            [[ -n "$FLAG_NOTES" ]] && notes="$FLAG_NOTES"
            [[ -n "$FLAG_LIST" ]] && target_list=$(_reminder_match_list "$FLAG_LIST")
            
            # Parse positional modifiers
            for arg in "${args[@]}"; do
                if [[ "$arg" == +[0-9]* ]] && [[ -z "$FLAG_DUE" ]]; then
                    days="${arg#+}"
                elif [[ "$arg" == "today" || "$arg" == "td" ]] && [[ -z "$FLAG_DUE" ]]; then
                    days=0
                elif [[ "$arg" == "tmr" || "$arg" == "tomorrow" ]] && [[ -z "$FLAG_DUE" ]]; then
                    days=1
                elif [[ "$arg" == @* ]] && [[ -z "$FLAG_DUE" ]]; then
                    local date_part="${arg#@}"
                    if [[ "$date_part" == [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] ]]; then
                        absolute_date="$date_part"
                    elif [[ "$date_part" == [0-9][0-9]-[0-9][0-9] ]]; then
                        local current_year=$(date +%Y)
                        local target_date="${current_year}-${date_part}"
                        local today_date=$(date +%Y-%m-%d)
                        if [[ "$target_date" < "$today_date" ]]; then
                            absolute_date="$((current_year + 1))-${date_part}"
                        else
                            absolute_date="$target_date"
                        fi
                    fi
                elif [[ "$arg" == ":H" || "$arg" == ":h" || "$arg" == "high" ]] && [[ -z "$FLAG_PRIORITY" ]]; then
                    priority=1
                elif [[ "$arg" == ":M" || "$arg" == ":m" || "$arg" == "med" ]] && [[ -z "$FLAG_PRIORITY" ]]; then
                    priority=5
                elif [[ "$arg" == ":L" || "$arg" == ":l" || "$arg" == "low" ]] && [[ -z "$FLAG_PRIORITY" ]]; then
                    priority=9
                else
                    new_args+=("$arg")
                fi
            done
            
            if [[ ${#new_args[@]} -eq 0 ]]; then
                echo "❌ No task content provided"
                return 1
            fi
            
            local item="${new_args[*]}"
            local pri_str=""
            [[ $priority -eq 1 ]] && pri_str=" [:H]"
            [[ $priority -eq 5 ]] && pri_str=" [:M]"
            [[ $priority -eq 9 ]] && pri_str=" [:L]"
            local notes_str=""
            [[ -n "$notes" ]] && notes_str=" [📝]"
            
            if [[ -n "$absolute_date" ]]; then
                if _reminder_add_with_absolute_date "$item" "$absolute_date" "$target_list" "$priority" "$notes"; then
                    if [[ -n "$target_list" ]]; then
                        echo "✅ Added to $target_list: $item (due: $absolute_date)$pri_str$notes_str"
                    else
                        echo "✅ Added: $item (due: $absolute_date)$pri_str$notes_str"
                    fi
                else
                    echo "❌ Failed to add reminder"
                fi
            else
                if _reminder_add_with_date "$item" "$days" "$target_list" "$priority" "$notes"; then
                    local due_date=$(date -v+${days}d +%Y-%m-%d)
                    if [[ -n "$target_list" ]]; then
                        echo "✅ Added to $target_list: $item (due: $due_date)$pri_str$notes_str"
                    else
                        echo "✅ Added: $item (due: $due_date)$pri_str$notes_str"
                    fi
                else
                    echo "❌ Failed to add reminder"
                fi
            fi
            ;;
        
        # Mark as done
        done|d)
            if [[ -z "$*" ]]; then
                echo "❌ Usage: todo done [list] <search>"
                return 1
            fi
            # Check if first arg is a list
            local first_arg="$1"
            local matched_list=$(_reminder_match_list "$first_arg")
            local search_term
            local target_list
            
            if [[ -n "$matched_list" ]] && [[ $# -gt 1 ]]; then
                shift
                search_term="$*"
                target_list="$matched_list"
            else
                search_term="$*"
                target_list=""  # Will search all lists
            fi
            
            local completed=$(_reminder_complete "$search_term" "$target_list")
            if [[ -n "$completed" ]]; then
                echo "✅ Done: $completed"
            else
                echo "❌ No matching reminder found: $search_term"
            fi
            ;;
        
        # Edit a reminder
        edit|e)
            if [[ $# -lt 2 ]]; then
                echo "❌ Usage: todo edit <search> <new name>"
                return 1
            fi
            local search_term="$1"
            shift
            local new_name="$*"
            
            # First find the reminder
            local found=$(_reminder_find "$search_term" "")
            if [[ -z "$found" ]]; then
                echo "❌ No matching reminder found: $search_term"
                return 1
            fi
            
            # Parse TSV result (name\tlist)
            local old_name=$(echo "$found" | cut -f1)
            local reminder_list=$(echo "$found" | cut -f2)
            
            echo "📝 Edit: \"$old_name\" → \"$new_name\""
            printf "Confirm? (y/N): "
            read -r confirm
            
            if [[ "$confirm" =~ ^[Yy]$ ]]; then
                local edited=$(_reminder_edit "$search_term" "$new_name" "$reminder_list")
                if [[ -n "$edited" ]]; then
                    echo "✅ Updated: $old_name → $new_name"
                else
                    echo "❌ Failed to edit"
                fi
            else
                echo "❌ Cancelled"
            fi
            ;;
        
        # Delete reminder
        rm|del|delete)
            if [[ -z "$*" ]]; then
                echo "❌ Usage: todo rm [list] <search>"
                return 1
            fi
            # Check if first arg is a list
            local first_arg="$1"
            local matched_list=$(_reminder_match_list "$first_arg")
            local search_term
            local target_list
            
            if [[ -n "$matched_list" ]] && [[ $# -gt 1 ]]; then
                shift
                search_term="$*"
                target_list="$matched_list"
            else
                search_term="$*"
                target_list=""  # Will search all lists
            fi
            
            # First find the reminder to show what will be deleted
            local found=$(_reminder_find "$search_term" "$target_list")
            if [[ -z "$found" ]]; then
                echo "❌ No matching reminder found: $search_term"
                return 1
            fi
            
            # Parse TSV result (name\tlist)
            local reminder_name=$(echo "$found" | cut -f1)
            local reminder_list=$(echo "$found" | cut -f2)
            
            # Show what will be deleted and ask for confirmation
            echo "⚠️  Will delete: \"$reminder_name\" from [$reminder_list]"
            printf "Confirm? (y/N): "
            read -r confirm
            
            if [[ "$confirm" =~ ^[Yy]$ ]]; then
                local deleted=$(_reminder_delete "$search_term" "$target_list")
                if [[ -n "$deleted" ]]; then
                    echo "🗑️  Deleted: $deleted"
                else
                    echo "❌ Failed to delete"
                fi
            else
                echo "❌ Cancelled"
            fi
            ;;
        
        # Batch complete reminders matching patterns
        done-all|da)
            if [[ -z "$*" ]]; then
                echo "❌ Usage: todo done-all <pattern1> [pattern2] ..."
                echo "   Completes ALL reminders matching any pattern"
                echo "   Example: todo done-all meeting report"
                return 1
            fi
            
            # Collect all patterns
            local patterns=("$@")
            
            # Find all matching reminders from both caches (case-insensitive)
            local matches=()
            local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
            local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
            
            # Search scheduled cache (TSV: date\tflag\tname\tlist\tnotes)
            if [[ -f "$scheduled_cache" ]]; then
                while IFS= read -r line; do
                    local line_lower=$(echo "$line" | tr '[:upper:]' '[:lower:]')
                    for pattern in "${patterns[@]}"; do
                        local pattern_lower=$(echo "$pattern" | tr '[:upper:]' '[:lower:]')
                        if [[ "$line_lower" == *"$pattern_lower"* ]]; then
                            local name=$(echo "$line" | cut -f3)
                            local list=$(echo "$line" | cut -f4)
                            matches+=("${name}${TODO_FIELD_SEP}${list}")
                            break
                        fi
                    done
                done < "$scheduled_cache"
            fi
            
            # Search unscheduled cache (TSV: flag\tname\tlist\tnotes)
            if [[ -f "$unscheduled_cache" ]]; then
                while IFS= read -r line; do
                    local line_lower=$(echo "$line" | tr '[:upper:]' '[:lower:]')
                    for pattern in "${patterns[@]}"; do
                        local pattern_lower=$(echo "$pattern" | tr '[:upper:]' '[:lower:]')
                        if [[ "$line_lower" == *"$pattern_lower"* ]]; then
                            local name=$(echo "$line" | cut -f2)
                            local list=$(echo "$line" | cut -f3)
                            matches+=("${name}${TODO_FIELD_SEP}${list}")
                            break
                        fi
                    done
                done < "$unscheduled_cache"
            fi
            
            if [[ ${#matches[@]} -eq 0 ]]; then
                echo "❌ No reminders matching: ${patterns[*]}"
                return 1
            fi
            
            echo "⚠️  Found ${#matches[@]} reminder(s) to complete:"
            echo ""
            local i=1
            for match in "${matches[@]}"; do
                local name=$(echo "$match" | cut -f1)
                local list=$(echo "$match" | cut -f2)
                printf "  %d. %s [%s]\n" "$i" "$name" "$list"
                ((i++))
            done
            echo ""
            printf "Complete ALL? (yes/N): "
            read -r confirm
            
            if [[ "$confirm" == "yes" ]]; then
                local done_count=0
                for match in "${matches[@]}"; do
                    local name=$(echo "$match" | cut -f1)
                    local list=$(echo "$match" | cut -f2)
                    local result=$(_reminder_complete "$name" "$list")
                    if [[ -n "$result" ]]; then
                        echo "✅ Done: $result"
                        ((done_count++))
                    fi
                done
                echo ""
                echo "🎉 Completed $done_count reminder(s)"
            else
                echo "❌ Cancelled (type 'yes' to confirm)"
            fi
            ;;
        
        # Batch delete reminders matching patterns
        purge)
            if [[ -z "$*" ]]; then
                echo "❌ Usage: todo purge <pattern1> [pattern2] ..."
                echo "   Deletes ALL reminders matching any pattern"
                echo "   Example: todo purge test draft"
                return 1
            fi
            
            # Collect all patterns
            local patterns=("$@")
            
            # Find all matching reminders from both caches (case-insensitive)
            local matches=()
            local scheduled_cache="$TODO_CACHE_DIR/scheduled.cache"
            local unscheduled_cache="$TODO_CACHE_DIR/unscheduled.cache"
            
            # Search scheduled cache (TSV: date\tflag\tname\tlist\tnotes)
            if [[ -f "$scheduled_cache" ]]; then
                while IFS= read -r line; do
                    local line_lower=$(echo "$line" | tr '[:upper:]' '[:lower:]')
                    for pattern in "${patterns[@]}"; do
                        local pattern_lower=$(echo "$pattern" | tr '[:upper:]' '[:lower:]')
                        if [[ "$line_lower" == *"$pattern_lower"* ]]; then
                            local name=$(echo "$line" | cut -f3)
                            local list=$(echo "$line" | cut -f4)
                            matches+=("${name}${TODO_FIELD_SEP}${list}")
                            break
                        fi
                    done
                done < "$scheduled_cache"
            fi
            
            # Search unscheduled cache (TSV: flag\tname\tlist\tnotes)
            if [[ -f "$unscheduled_cache" ]]; then
                while IFS= read -r line; do
                    local line_lower=$(echo "$line" | tr '[:upper:]' '[:lower:]')
                    for pattern in "${patterns[@]}"; do
                        local pattern_lower=$(echo "$pattern" | tr '[:upper:]' '[:lower:]')
                        if [[ "$line_lower" == *"$pattern_lower"* ]]; then
                            local name=$(echo "$line" | cut -f2)
                            local list=$(echo "$line" | cut -f3)
                            matches+=("${name}${TODO_FIELD_SEP}${list}")
                            break
                        fi
                    done
                done < "$unscheduled_cache"
            fi
            
            if [[ ${#matches[@]} -eq 0 ]]; then
                echo "❌ No reminders matching: ${patterns[*]}"
                return 1
            fi
            
            echo "⚠️  Found ${#matches[@]} reminder(s) matching:"
            echo ""
            local i=1
            for match in "${matches[@]}"; do
                local name=$(echo "$match" | cut -f1)
                local list=$(echo "$match" | cut -f2)
                printf "  %d. %s [%s]\n" "$i" "$name" "$list"
                ((i++))
            done
            echo ""
            printf "Delete ALL? (yes/N): "
            read -r confirm
            
            if [[ "$confirm" == "yes" ]]; then
                local deleted_count=0
                for match in "${matches[@]}"; do
                    local name=$(echo "$match" | cut -f1)
                    local list=$(echo "$match" | cut -f2)
                    local result=$(_reminder_delete "$name" "$list")
                    if [[ -n "$result" ]]; then
                        echo "🗑️  Deleted: $result"
                        ((deleted_count++))
                    fi
                done
                echo ""
                echo "✅ Deleted $deleted_count reminder(s)"
            else
                echo "❌ Cancelled (type 'yes' to confirm)"
            fi
            ;;
        
        # Show all scheduled
        all)
            if ! _todo_has_cache; then
                if _todo_is_refreshing; then
                    echo "⏳ Syncing with Apple Reminders..."
                    echo "   Please try again in ~1 minute."
                else
                    echo "📡 First run - syncing with Apple Reminders in background..."
                    echo "   Please try again in ~1 minute."
                    { _todo_background_refresh & } &>/dev/null
                    disown 2>/dev/null
                fi
                return 0
            fi
            
            local timestamp=$(_todo_cache_timestamp)
            echo "📅 All Scheduled (Updated: $timestamp)"
            echo ""
            _reminder_scheduled_table "999"
            echo ""
            local count=$(_reminder_scheduled_count)
            echo "📊 $count scheduled"
            
            # Background refresh - only if not already running
            if ! _todo_is_refreshing; then
                { _todo_background_refresh & } &>/dev/null
                disown 2>/dev/null
            fi
            ;;
        
        # Show unscheduled (no due date) tasks
        inbox|unscheduled|nodate)
            if ! _todo_has_cache; then
                if _todo_is_refreshing; then
                    echo "⏳ Syncing with Apple Reminders..."
                    echo "   Please try again in ~1 minute."
                else
                    echo "📡 First run - syncing with Apple Reminders in background..."
                    echo "   Please try again in ~1 minute."
                    { _todo_background_refresh & } &>/dev/null
                    disown 2>/dev/null
                fi
                return 0
            fi
            
            local timestamp=$(_todo_cache_timestamp)
            echo "📥 Unscheduled Tasks (Updated: $timestamp)"
            echo ""
            _reminder_unscheduled_table "999"
            echo ""
            local count=$(_reminder_unscheduled_count)
            echo "📊 $count unscheduled"
            
            # Background refresh - only if not already running
            if ! _todo_is_refreshing; then
                { _todo_background_refresh & } &>/dev/null
                disown 2>/dev/null
            fi
            ;;
        
        # Show all lists with pending counts
        overview|ov)
            echo "📋 All Lists Overview"
            echo "─────────────────────────────"
            local lists=$(_reminder_lists)
            while IFS= read -r list_name; do
                [[ -z "$list_name" ]] && continue
                local count=$(_reminder_count "$list_name")
                printf "  "
                _pad_to_width "$list_name" 16
                if [[ "$count" -gt 0 ]]; then
                    printf "%s pending\n" "$count"
                else
                    printf "✨\n"
                fi
            done <<< "$lists"
            ;;
        
        # Show available lists
        lists)
            echo "📋 Apple Reminder Lists:"
            _reminder_lists
            ;;
        
        # Retry failed async operations
        retry)
            _todo_retry_failed
            ;;
        
        # Clear/dismiss failed operations
        clear-failed)
            _todo_clear_failed
            ;;
        
        help|--help|-h)
            _todo_help
            ;;
        
        *)
            # ============================================
            # Mixed Mode: Flags + Positional Arguments
            # Flags take precedence over positional inference
            # ============================================
            
            # Step 1: Parse explicit flags from ALL arguments (including $cmd)
            _todo_parse_flags "$cmd" "$@"
            
            # Step 2: Process remaining args for positional modifiers
            local args=("${FLAG_REMAINING_ARGS[@]}")
            local days=7
            local absolute_date=""
            local priority=0
            local notes=""
            local target_list=""
            local new_args=()
            
            # Apply flag values first (they take precedence)
            [[ -n "$FLAG_DUE_DAYS" ]] && days="$FLAG_DUE_DAYS"
            [[ -n "$FLAG_DUE_ABSOLUTE" ]] && absolute_date="$FLAG_DUE_ABSOLUTE"
            [[ -n "$FLAG_PRIORITY" ]] && priority="$FLAG_PRIORITY"
            [[ -n "$FLAG_NOTES" ]] && notes="$FLAG_NOTES"
            [[ -n "$FLAG_LIST" ]] && target_list=$(_reminder_match_list "$FLAG_LIST")
            
            # Step 3: Parse positional modifiers from remaining args
            for arg in "${args[@]}"; do
                # Skip if already set by flags
                if [[ "$arg" == +[0-9]* ]] && [[ -z "$FLAG_DUE" ]]; then
                    days="${arg#+}"
                elif [[ "$arg" == "today" || "$arg" == "td" ]] && [[ -z "$FLAG_DUE" ]]; then
                    days=0
                elif [[ "$arg" == "tmr" || "$arg" == "tomorrow" ]] && [[ -z "$FLAG_DUE" ]]; then
                    days=1
                elif [[ "$arg" == @* ]] && [[ -z "$FLAG_DUE" ]]; then
                    local date_part="${arg#@}"
                    if [[ "$date_part" == [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] ]]; then
                        absolute_date="$date_part"
                    elif [[ "$date_part" == [0-9][0-9]-[0-9][0-9] ]]; then
                        local current_year=$(date +%Y)
                        local target_date="${current_year}-${date_part}"
                        local today=$(date +%Y-%m-%d)
                        if [[ "$target_date" < "$today" ]]; then
                            absolute_date="$((current_year + 1))-${date_part}"
                        else
                            absolute_date="$target_date"
                        fi
                    fi
                elif [[ "$arg" == ":H" || "$arg" == ":h" || "$arg" == "high" ]] && [[ -z "$FLAG_PRIORITY" ]]; then
                    priority=1
                elif [[ "$arg" == ":M" || "$arg" == ":m" || "$arg" == "med" ]] && [[ -z "$FLAG_PRIORITY" ]]; then
                    priority=5
                elif [[ "$arg" == ":L" || "$arg" == ":l" || "$arg" == "low" ]] && [[ -z "$FLAG_PRIORITY" ]]; then
                    priority=9
                else
                    new_args+=("$arg")
                fi
            done
            
            # Step 4: Check for list match in first arg (only if not set by flag)
            local first_arg="${new_args[0]:-}"
            local matched_list=""
            
            if [[ -n "$target_list" ]]; then
                # List was set by -l flag
                matched_list="$target_list"
            elif [[ -n "$first_arg" ]]; then
                # Try to match first arg as a list
                matched_list=$(_reminder_match_list "$first_arg")
                if [[ -n "$matched_list" ]]; then
                    # Remove list name from content args
                    new_args=("${new_args[@]:1}")
                fi
            fi
            
            # Step 5: Build the content
            local content_args=("${new_args[@]}")
            
            if [[ ${#content_args[@]} -gt 0 ]]; then
                # There's content - add a task
                local item="${content_args[*]}"
                local pri_str=""
                [[ $priority -eq 1 ]] && pri_str=" [:H]"
                [[ $priority -eq 5 ]] && pri_str=" [:M]"
                [[ $priority -eq 9 ]] && pri_str=" [:L]"
                
                local notes_str=""
                [[ -n "$notes" ]] && notes_str=" [📝]"
                
                local list_to_use="${matched_list:-}"
                
                if [[ -n "$absolute_date" ]]; then
                    if _reminder_add_with_absolute_date "$item" "$absolute_date" "$list_to_use" "$priority" "$notes"; then
                        if [[ -n "$list_to_use" ]]; then
                            echo "✅ Added to $list_to_use: $item (due: $absolute_date)$pri_str$notes_str"
                        else
                            echo "✅ Added: $item (due: $absolute_date)$pri_str$notes_str"
                        fi
                    else
                        echo "❌ Failed to add reminder"
                    fi
                else
                    if _reminder_add_with_date "$item" "$days" "$list_to_use" "$priority" "$notes"; then
                        local due_date=$(date -v+${days}d +%Y-%m-%d)
                        if [[ -n "$list_to_use" ]]; then
                            echo "✅ Added to $list_to_use: $item (due: $due_date)$pri_str$notes_str"
                        else
                            echo "✅ Added: $item (due: $due_date)$pri_str$notes_str"
                        fi
                    else
                        echo "❌ Failed to add reminder"
                    fi
                fi
            elif [[ -n "$matched_list" ]]; then
                # List matched but no content - show that list
                echo "📝 $matched_list"
                echo ""
                _reminder_table "$matched_list" "" "false"
                echo ""
                local count=$(_reminder_count "$matched_list")
                echo "📊 $count pending"
            else
                _todo_help
            fi
            ;;
    esac
}

# Help
_todo_help() {
    local default_list=$(_todo_get_default_list)
    cat << EOF
📝 TODO Manager (Apple Reminders)

Usage: todo [list] <content> [modifiers]

View:
  todo                       Scheduled tasks (top 6)
  todo all                   All scheduled tasks
  todo inbox                 Tasks without due date
  todo <list>                Tasks in matched list
  todo overview              All lists with counts

Add (content first, modifiers after):
  todo <text>                Add to $default_list (default: 7 days)
  todo <text> today          Due today (+0)
  todo <text> tmr            Due tomorrow (+1)
  todo <text> +N             Due in N days
  todo <text> @YYYY-MM-DD    Due on specific date
  todo <text> @MM-DD         Due on month-day (auto year)
  todo <list> <text> ...     Add to matched list

Priority (anywhere in modifiers):
  todo <text> :H             High priority (red)
  todo <text> :M             Medium priority (yellow)
  todo <text> :L             Low priority (blue)
  todo <text> high/med/low   Alternative syntax

Explicit Flags (override positional):
  -l, --list <name>          Specify list explicitly
  -d, --due <date>           Specify due date
      today, tmr, +N, @YYYY-MM-DD, @MM-DD
  -p, --priority <level>     H, M, L (high/med/low)
  -n, --notes "text"         Add notes/description

Combine modifiers:
  todo <text> today :H       Today, high priority
  todo <text> +30 :M         30 days, medium priority
  todo <list> <text> tmr :H  To list, tomorrow, high priority

Actions:
  todo done <search>         Mark done (all lists)
  todo done <list> <search>  Mark done in specific list
  todo edit <search> <new>   Edit task name
  todo rm <search>           Delete (with confirmation)

Batch:
  todo done-all <p1> [p2]    Complete all matching patterns
  todo purge <p1> [p2]       Delete all matching patterns

Sync:
  todo retry                 Retry failed operations
  todo clear-failed          Dismiss failed operations

Lists:
  todo lists                 Show all lists

Examples:
  todo buy milk today        # Due today
  todo inbox                 # Show tasks without due date
  todo call mom tmr :H       # Tomorrow, high priority
  todo work review +30       # Work list, 30 days
  todo done review           # Complete matching task
  todo done-all test draft   # Complete multiple matches
  todo purge old backup      # Delete multiple matches

  # Using explicit flags:
  todo buy milk -l Shopping -d today -p H
  todo review Q1 report -l Work -d +14 -n "focus on revenue"
  todo Call doctor -l Personal -n "annual checkup"
EOF
}

# ============================================
# Zsh Tab Completion
# ============================================

_todo_completion() {
    local -a commands lists flags
    commands=(
        'all:Show all scheduled tasks'
        'inbox:Show tasks without due date'
        'done:Mark a task as complete'
        'done-all:Complete all matching patterns'
        'da:Complete all matching patterns (alias)'
        'edit:Edit a task name'
        'rm:Delete a task'
        'purge:Delete all matching patterns'
        'overview:All lists with counts'
        'lists:Show all reminder lists'
        'retry:Retry failed sync operations'
        'clear-failed:Dismiss failed operations'
        'help:Show help'
    )
    
    flags=(
        '-l:Specify list'
        '--list:Specify list'
        '-d:Specify due date'
        '--due:Specify due date'
        '-p:Specify priority'
        '--priority:Specify priority'
        '-n:Add notes'
        '--notes:Add notes'
    )
    
    # Get reminder lists dynamically
    local list_names=$(_reminder_lists 2>/dev/null)
    while IFS= read -r name; do
        [[ -n "$name" ]] && lists+=("${name}:Show/add to ${name}")
    done <<< "$list_names"
    
    if [[ $CURRENT -eq 2 ]]; then
        _describe -t commands 'todo commands' commands
        _describe -t lists 'reminder lists' lists
        _describe -t flags 'flags' flags
    elif [[ $CURRENT -eq 3 ]]; then
        case "${words[2]}" in
            done|rm|edit)
                _message "search term"
                ;;
            -l|--list)
                _describe -t lists 'reminder lists' lists
                ;;
            -d|--due)
                local -a dates
                dates=('today:Due today' 'tmr:Due tomorrow' '+7:Due in 7 days')
                _describe -t dates 'due date' dates
                ;;
            -p|--priority)
                local -a priorities
                priorities=('H:High priority' 'M:Medium priority' 'L:Low priority')
                _describe -t priorities 'priority' priorities
                ;;
            *)
                _message "task content"
                _describe -t flags 'flags' flags
                ;;
        esac
    else
        _describe -t flags 'flags' flags
    fi
}

compdef _todo_completion todo
