#!/bin/bash
# check_data.sh - Checks the Scribe-Data data before update_data.sh converts it
#
# This script is sourced by update_data.sh after the data is filtered and queried, and it uses its
# variables and logging functions. Run ./update_data.sh rather than this script.
#
# The data is checked before it's converted so that missing data or a large drop in data isn't deployed:
#   - scribe-data cc checks that the data has all the forms that the contracts need.
#   - scribe-data clf checks that no data type has less than DATA_DROP_FAIL_UNDER% of the previous update's total.
# Drops in the totals of fields are reported, but don't stop the update.
# If ALLOW_DATA_DROP is true, a drop in data is reported and the update continues.
# Missing contract forms always stop the update, as they need to be fixed in the Scribe-Data contracts.

# MARK: Config

# The data checks stop the update if a data type has less than this percent of the previous update's total.
DATA_DROP_FAIL_UNDER=${DATA_DROP_FAIL_UNDER:-80}

# Set to true to report a drop in data but continue the update, e.g. when Wikidata data was removed on purpose.
ALLOW_DATA_DROP=${ALLOW_DATA_DROP:-false}

# Log files with the data totals of the previous update and of this update.
# The data update workflow downloads the previous log files and uploads the new ones after a deployment.
PREVIOUS_DATA_LOGS_DIR="$PROJECT_ROOT/data_logs/previous"
NEW_DATA_LOGS_DIR="$PROJECT_ROOT/data_logs/latest"

log "🔍 Checking the data before converting it..."

DATA_CHECK_FAILURES=()
DATA_CHECK_DETAILS=""
DATA_DROPS=""
DATA_FIELD_DROPS=""
DATA_DROP_CHECKED=false
SCRIBE_DATA_LOG_FILES_DIR="./scribe_data_log_files" # scribe-data glf always saves log files here

# Log each line of a multiline message.
log_lines() {
    while IFS= read -r line; do
        if [ -n "$line" ]; then
            log "    $line"
        fi
    done <<< "$1"
}

# Keep the drops in clf's output and round them, e.g. "- English nouns: 49.70997679814385%" to "- English nouns: 49.7%".
format_data_drops() {
    grep '^- ' | awk '{ if ($NF ~ /^[0-9.]+%$/) { sub(/%$/, "", $NF); $NF = sprintf("%.1f%%", $NF) } print }'
}

# Contracts

# The data is checked against the contracts that it was filtered with.
log "Running: scribe-data cc -cd $CONTRACTS_DIR -od $FILTERED_EXPORT_DIR"
if CC_OUTPUT=$(scribe-data cc -cd "$CONTRACTS_DIR" -od "$FILTERED_EXPORT_DIR" 2>&1); then
    success "The data has all forms that the contracts need"
else
    # scribe-data cc exits with 1 if forms are missing or if the check couldn't be run, so the missing forms are read from its output.
    MISSING_FORMS=$(sed -n '/^Missing Forms:/,$p' <<< "$CC_OUTPUT" | sed '1d;/^$/d')
    if [ -z "$MISSING_FORMS" ]; then
        echo "$CC_OUTPUT"
        error "Failed to check the data against the contracts"
        exit 1
    fi

    DATA_CHECK_FAILURES+=("contracts")
    DATA_CHECK_DETAILS+="Forms that the contracts need but are missing from the data:"$'\n'"$MISSING_FORMS"$'\n'
    error "Forms that the contracts need are missing from the data:"
    log_lines "$MISSING_FORMS"
fi

# Log Files

mkdir -p "$SCRIBE_DATA_LOG_FILES_DIR"
PREVIOUS_TYPES_LOG=$(find "$PREVIOUS_DATA_LOGS_DIR" -name "scribe_data_log_file_data_types_*.json" 2>/dev/null | sort | tail -n 1)
PREVIOUS_FIELDS_LOG=$(find "$PREVIOUS_DATA_LOGS_DIR" -name "scribe_data_log_file_data_type_fields_*.json" 2>/dev/null | sort | tail -n 1)

if [ -n "$PREVIOUS_TYPES_LOG" ]; then
    cp "$PREVIOUS_TYPES_LOG" "$SCRIBE_DATA_LOG_FILES_DIR/"
fi
if [ -n "$PREVIOUS_FIELDS_LOG" ]; then
    cp "$PREVIOUS_FIELDS_LOG" "$SCRIBE_DATA_LOG_FILES_DIR/"
fi

log "Running: scribe-data glf -od $FILTERED_EXPORT_DIR"
scribe-data glf -od "$FILTERED_EXPORT_DIR" > /dev/null || {
    error "Failed to generate the data types log file"
    exit 1
}
scribe-data glf -if -od "$FILTERED_EXPORT_DIR" > /dev/null || {
    error "Failed to generate the data type fields log file"
    exit 1
}
NEW_TYPES_LOG=$(find "$SCRIBE_DATA_LOG_FILES_DIR" -name "scribe_data_log_file_data_types_*.json" | sort | tail -n 1)
NEW_FIELDS_LOG=$(find "$SCRIBE_DATA_LOG_FILES_DIR" -name "scribe_data_log_file_data_type_fields_*.json" | sort | tail -n 1)

# Data Drop

if [ -z "$PREVIOUS_TYPES_LOG" ]; then
    warning "There's no log file from a previous update in $PREVIOUS_DATA_LOGS_DIR, so the data drop check is skipped"
else
    DATA_DROP_CHECKED=true
    log "Comparing the data with $(basename "$PREVIOUS_TYPES_LOG")"

    if CLF_OUTPUT=$(scribe-data clf -fu "$DATA_DROP_FAIL_UNDER" 2>&1); then
        success "Every data type has at least ${DATA_DROP_FAIL_UNDER}% of the previous update's total"
    elif grep -q -- "--fail-under (-fu) threshold" <<< "$CLF_OUTPUT"; then
        DATA_DROPS=$(format_data_drops <<< "$CLF_OUTPUT")
        DATA_CHECK_FAILURES+=("data_drop")
        DATA_CHECK_DETAILS+="Data types with less than ${DATA_DROP_FAIL_UNDER}% of the previous update's total:"$'\n'"$DATA_DROPS"$'\n'
        error "Data types with less than ${DATA_DROP_FAIL_UNDER}% of the previous update's total:"
        log_lines "$DATA_DROPS"
    else
        echo "$CLF_OUTPUT"
        error "Failed to compare the data with the previous update"
        exit 1
    fi

    # Fields with little data can change a lot between updates, so their drops are only reported.
    # The lexeme IDs and fields of data types that failed the check above would repeat its result, so they're left out.
    if [ -n "$PREVIOUS_FIELDS_LOG" ] && ! CLF_FIELDS_OUTPUT=$(scribe-data clf -if -fu "$DATA_DROP_FAIL_UNDER" 2>&1); then
        DATA_FIELD_DROPS=$(format_data_drops <<< "$CLF_FIELDS_OUTPUT" | grep -v " lexemeID: " || true)
        while IFS= read -r drop; do
            if [ -n "$drop" ]; then
                DATA_FIELD_DROPS=$(grep -v -F -e "${drop%%:*} " <<< "$DATA_FIELD_DROPS" || true)
            fi
        done <<< "$DATA_DROPS"

        if [ -n "$DATA_FIELD_DROPS" ]; then
            warning "Fields with less than ${DATA_DROP_FAIL_UNDER}% of the previous update's total (this doesn't stop the update):"
            log_lines "$DATA_FIELD_DROPS"
        fi
    fi
fi

# Save Log Files

mkdir -p "$NEW_DATA_LOGS_DIR"
rm -f "$NEW_DATA_LOGS_DIR"/scribe_data_log_file_*.json
cp "$NEW_TYPES_LOG" "$NEW_FIELDS_LOG" "$NEW_DATA_LOGS_DIR/"
log "Saved this update's log files to $NEW_DATA_LOGS_DIR"

if [ -n "$GITHUB_OUTPUT" ]; then
    {
        echo "DATA_DROP_FAIL_UNDER=$DATA_DROP_FAIL_UNDER"
        echo "DATA_DROP_CHECKED=$DATA_DROP_CHECKED"
        echo "DATA_CHECK_FAILURES=${DATA_CHECK_FAILURES[*]}"
        echo "DATA_CHECK_DETAILS<<EOF_DATA_CHECK_DETAILS"
        printf '%s' "$DATA_CHECK_DETAILS"
        echo "EOF_DATA_CHECK_DETAILS"
        echo "DATA_FIELD_DROPS<<EOF_DATA_FIELD_DROPS"
        if [ -n "$DATA_FIELD_DROPS" ]; then
            printf '%s\n' "$DATA_FIELD_DROPS"
        fi
        echo "EOF_DATA_FIELD_DROPS"
    } >> "$GITHUB_OUTPUT"
fi

# Result

if [ ${#DATA_CHECK_FAILURES[@]} -eq 0 ]; then
    DATA_CHECK_SUMMARY="Passed"
    success "Data checks passed"
elif [[ " ${DATA_CHECK_FAILURES[*]} " == *" contracts "* ]]; then
    error "Data checks failed (${DATA_CHECK_FAILURES[*]}), so the update was stopped before converting the data"
    error "Missing contract forms need to be fixed in the Scribe-Data contracts, as ALLOW_DATA_DROP only allows a drop in data"
    exit 1
elif [ "$ALLOW_DATA_DROP" = "true" ]; then
    DATA_CHECK_SUMMARY="Failed (${DATA_CHECK_FAILURES[*]}), but allowed with ALLOW_DATA_DROP"
    warning "Data checks failed (${DATA_CHECK_FAILURES[*]}), but the update continues as ALLOW_DATA_DROP is true"
else
    error "Data checks failed (${DATA_CHECK_FAILURES[*]}), so the update was stopped before converting the data"
    error "If the drop in data is expected, run the update again with ALLOW_DATA_DROP=true"
    exit 1
fi

if [ "$DATA_DROP_CHECKED" != "true" ]; then
    DATA_CHECK_SUMMARY+=" (no previous log file, so the data drop check was skipped)"
fi
