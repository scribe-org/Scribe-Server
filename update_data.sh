#!/bin/bash
# update_data.sh - Automated Scribe-Data update script for Scribe-Server

set -e  # exit immediately on error

# MARK: Config

TEMP_DIR="/tmp/scribe-data-update"
PACKS_DIR="./packs/sqlite"
VENV_DIR="./.venv"
LOG_FILE="/tmp/scribe-data-update.log"
SKIP_MIGRATION=${1:-false}

# The data checks stop the update if a data type has less than this percent of the previous update's total.
DATA_DROP_FAIL_UNDER=${DATA_DROP_FAIL_UNDER:-80}

# Set to true to report failed data checks but continue the update, e.g. when Wikidata data was removed on purpose.
ALLOW_DATA_DROP=${ALLOW_DATA_DROP:-false}

# Save project root.
PROJECT_ROOT=$(pwd)

# Log files with the data totals of the previous update and of this update.
# The data update workflow downloads the previous log files and uploads the new ones after a deployment.
PREVIOUS_DATA_LOGS_DIR="$PROJECT_ROOT/data_logs/previous"
NEW_DATA_LOGS_DIR="$PROJECT_ROOT/data_logs/latest"

# Record start time so the run duration can be reported.
START_EPOCH=$(date +%s)

# Define target languages and data types.
TARGET_LANGUAGES=("english" "french" "german" "italian" "spanish" "portuguese" "russian" "swedish")

# Data types derived from the Wikidata lexeme dump and filtered by contracts.
DATA_TYPES=("nouns" "verbs" "emoji_keywords")

# Data types queried directly from Wikidata.
# These queries only return the needed fields, so the results aren't filtered.
PROFANITY_LANGUAGES=("${TARGET_LANGUAGES[@]}")
PREPOSITION_LANGUAGES=("german" "russian")
QUERY_DATA_TYPES=("profanity" "prepositions")
QUERY_MAX_ATTEMPTS=3
QUERY_RETRY_DELAY_SECONDS=30

ALL_DATA_TYPES=("${DATA_TYPES[@]}" "${QUERY_DATA_TYPES[@]}")

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # no color

# Logging functions.
log() {
    echo -e "${BLUE}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $1" | tee -a "$LOG_FILE"
}
error() {
    echo -e "${RED}[ERROR]${NC} $1" | tee -a "$LOG_FILE"
}
success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1" | tee -a "$LOG_FILE"
}
warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1" | tee -a "$LOG_FILE"
}

# Cleanup for temp directory.
cleanup() {
    if [ -d "$TEMP_DIR" ]; then
        log "Cleaning up temporary directory: $TEMP_DIR"
        rm -rf "$TEMP_DIR"
    fi
}
trap cleanup EXIT

# MARK: Enter TMP Dir

mkdir -p "$TEMP_DIR"
cd "$TEMP_DIR"

log "🚀 Starting Scribe-Data update process..."
log "Working directory: $(pwd)"
log "Log file: $LOG_FILE"

# MARK: Python / Pip

log "🐍 Checking Python environment..."
if ! command -v python3 &> /dev/null; then
    error "Python3 is not installed. Please install Python3 first."
    exit 1
fi

if ! command -v pip &> /dev/null && ! command -v pip3 &> /dev/null; then
    warning "pip not found. Attempting to download and install pip..."
    if [ ! -f "get-pip.py" ]; then
        log "Downloading get-pip.py from PyPA..."
        curl -sS https://bootstrap.pypa.io/get-pip.py -o get-pip.py || {
            error "Failed to download get-pip.py"
            exit 1
        }
    fi
    python3 get-pip.py || {
        error "Failed to install pip"
        exit 1
    }
    success "pip installed successfully"
fi

# MARK: Make Venv

log "🧪 Setting up virtual environment..."
if [ ! -d "$VENV_DIR" ]; then
    python3 -m venv "$VENV_DIR" || {
        error "Failed to create virtual environment"
        exit 1
    }
    success "Virtual environment created at $VENV_DIR"
else
    log "Using existing virtual environment at $VENV_DIR"
fi

log "🔬 Activating virtual environment..."
source "$VENV_DIR/bin/activate" || {
    error "Failed to activate virtual environment"
    exit 1
}
success "Virtual environment activated"

# MARK: Dependencies

log "📚 Installing Scribe-Data from PyPI..."
pip install --upgrade pip
pip install --upgrade scribe-data || {
    error "Failed to install Scribe-Data from PyPI"
    exit 1
}
SCRIBE_DATA_VERSION=$(pip show scribe-data 2>/dev/null | awk '/^Version:/ {print $2}')
success "Scribe-Data ${SCRIBE_DATA_VERSION:-latest} installed successfully"

# MARK: PyICU

# Toolforge has no pkg-config/icu-config; set ICU paths manually when needed.
# See: https://github.com/scribe-org/Scribe-Server/blob/main/TOOLFORGE.md#install-pyicu
# See: https://gitlab.pyicu.org/main/pyicu
log "📦 Building PyICU from source against local ICU..."
if ! command -v pkg-config >/dev/null 2>&1 || ! pkg-config --exists icu-i18n 2>/dev/null; then
    log "pkg-config/icu not found — setting ICU paths for Toolforge"
    export ICU_VERSION="${ICU_VERSION:-76}"
    export PYICU_LFLAGS="${PYICU_LFLAGS:--L/usr/lib/x86_64-linux-gnu -licui18n -licuuc -licudata}"
    export PYICU_CFLAGS="${PYICU_CFLAGS:--I/usr/include}"
fi
pip install --force-reinstall --no-binary :all: PyICU || {
    error "Failed to build PyICU from source"
    exit 1
}
python3 -c "import icu" || {
    error "PyICU installed but import failed (import icu)"
    exit 1
}
success "PyICU built from source successfully"

# MARK: Export Contracts

# Data contracts are exported fresh from Scribe-Data on every run.
# This ensures that the contracts that are served with the data are up to date.
CONTRACTS_DIR="./scribe_data_contracts"
log "📜 Exporting latest data contracts from Scribe-Data..."
rm -rf "$CONTRACTS_DIR"
scribe-data ec -od "$CONTRACTS_DIR" || {
    error "Failed to export data contracts"
    exit 1
}

if [ ! -d "$CONTRACTS_DIR" ]; then
    error "Contracts export reported success but $CONTRACTS_DIR was not found"
    exit 1
fi
success "Data contracts exported to $CONTRACTS_DIR"

# MARK: Download Wikidata Dump First

DUMP_DIR="./scribe_data_wikidata_dumps_export"
DUMP_FILE="$DUMP_DIR/latest-lexemes.json.bz2"

if [ ! -f "$DUMP_FILE" ]; then
    log "📥 Downloading Wikidata lexeme dump..."
    # Auto-confirm the download prompt with "y" for the initial confirmation.
    echo "y" | scribe-data download -wdp "$DUMP_DIR" --dump-snapshot latest-lexemes || {
        error "Failed to download Wikidata dump"
        exit 1
    }
    success "Wikidata dump downloaded successfully"
else
    log "✅ Wikidata dump already exists: $DUMP_FILE"
fi

# MARK: Generate Language Data

log "⚡ Generating language data for target languages (auto-confirm)..."

# Convert arrays to space-separated strings (no quotes around the expansion).
LANG_STRING="${TARGET_LANGUAGES[*]}"
DATA_TYPES_STRING="${DATA_TYPES[*]}"

log "Languages: $LANG_STRING"
log "Data types: $DATA_TYPES_STRING"

# Calculate total number of combinations for the responses.
NUM_LANGUAGES=${#TARGET_LANGUAGES[@]}
NUM_DATA_TYPES=${#DATA_TYPES[@]}
TOTAL_COMBINATIONS=$((NUM_LANGUAGES * NUM_DATA_TYPES))

log "Total combinations to process: $TOTAL_COMBINATIONS"
log "Each combination will prompt to 'Use existing latest dump'"
log "Running: scribe-data get -l $LANG_STRING -dt $DATA_TYPES_STRING -wdp $DUMP_DIR"

# Send Down Arrow twice + Enter for each combination.
# This selects the 3rd option "Use existing latest dump".
{
    for ((i=1; i<=TOTAL_COMBINATIONS; i++)); do
        printf "\033[B\033[B\n"  # Down arrow, Down arrow, Enter
    done
} | scribe-data get -l $LANG_STRING -dt $DATA_TYPES_STRING -wdp "$DUMP_DIR"

success "Language data generated successfully"

# Sanity Check: Verify generated files.
log "🔍 Checking generated data in scribe_data_json_export..."
if [ -d "scribe_data_json_export" ]; then
    # List all generated JSON files organized by language.
    for lang in "${TARGET_LANGUAGES[@]}"; do
        if [ -d "scribe_data_json_export/$lang" ]; then
            log "📁 $lang:"
            find "scribe_data_json_export/$lang" -name "*.json" | sort | while read -r file; do
                filename=$(basename "$file")
                log "  ✅ $filename"
            done
        else
            log "⚠️  Missing directory: scribe_data_json_export/$lang"
        fi
    done

    # Count total files.
    total_files=$(find scribe_data_json_export -name "*.json" | wc -l)
    expected_files=$TOTAL_COMBINATIONS
    log "📊 Generated $total_files/$expected_files JSON files"

    if [ "$total_files" -lt "$expected_files" ]; then
        error "⚠️  Expected $expected_files files but only found $total_files"
        error "Some data may not have been generated successfully"
    fi
else
    error "scribe_data_json_export directory not found"
    exit 1
fi

# MARK: Filter Data

log "🔍 Filtering JSON data using contracts..."

FILTERED_EXPORT_DIR="./scribe_data_json_filtered"
mkdir -p "$FILTERED_EXPORT_DIR"

log "Running: scribe-data fd -cd $CONTRACTS_DIR -id scribe_data_json_export -od $FILTERED_EXPORT_DIR"
scribe-data fd -cd "$CONTRACTS_DIR" -id scribe_data_json_export -od "$FILTERED_EXPORT_DIR" || {
    error "Failed to filter JSON data"
    exit 1
}
success "JSON data filtered successfully"

# Debug: Check filtered files.
filtered_files=$(find "$FILTERED_EXPORT_DIR" -name "*.json" | wc -l)
log "📊 Generated $filtered_files filtered JSON files"

# MARK: Query Data

# Query a data type for a language from Wikidata, retrying if the query fails.
# Results are saved with the filtered data as they only include the needed fields.
query_data_type() {
    local lang=$1
    local data_type=$2
    local output_file="$FILTERED_EXPORT_DIR/$lang/$data_type.json"

    for ((attempt=1; attempt<=QUERY_MAX_ATTEMPTS; attempt++)); do
        log "Querying $lang $data_type (attempt $attempt/$QUERY_MAX_ATTEMPTS)..."
        rm -f "$output_file"
        scribe-data get -lang "$lang" -dt "$data_type" -od "$FILTERED_EXPORT_DIR" -o || true

        # Note: Query errors are printed by Scribe-Data, so we check for the output file.
        if [ -f "$output_file" ]; then
            log "  ✅ $lang $data_type"
            return 0
        fi

        if [ "$attempt" -lt "$QUERY_MAX_ATTEMPTS" ]; then
            warning "No data returned for $lang $data_type, retrying in ${QUERY_RETRY_DELAY_SECONDS}s..."
            sleep "$QUERY_RETRY_DELAY_SECONDS"
        fi
    done

    error "Failed to query $lang $data_type after $QUERY_MAX_ATTEMPTS attempts"
    exit 1
}

log "🔎 Querying profanity and prepositions from Wikidata..."

for lang in "${PROFANITY_LANGUAGES[@]}"; do
    query_data_type "$lang" "profanity"
done

for lang in "${PREPOSITION_LANGUAGES[@]}"; do
    query_data_type "$lang" "prepositions"
done

success "Profanity and prepositions queried successfully"

# MARK: Check Data

# The data is checked before it's converted so that missing data or a large drop in data isn't deployed:
#   - scribe-data cc checks that the data has all the forms that the contracts need.
#   - scribe-data clf checks that no data type has less than DATA_DROP_FAIL_UNDER% of the previous update's total.
# Drops in the totals of fields are reported, but don't stop the update.
# If ALLOW_DATA_DROP is true, failed checks are reported and the update continues.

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

log "Running: scribe-data cc -od $FILTERED_EXPORT_DIR"
CC_OUTPUT=$(scribe-data cc -od "$FILTERED_EXPORT_DIR" 2>&1) || {
    echo "$CC_OUTPUT"
    error "Failed to check the data against the contracts"
    exit 1
}

# scribe-data cc exits with 0 even if forms are missing, so its output is checked.
if grep -q "All languages have complete data contracts!" <<< "$CC_OUTPUT"; then
    success "The data has all forms that the contracts need"
else
    MISSING_FORMS=$(sed -n '/^Missing Forms:/,$p' <<< "$CC_OUTPUT" | sed '1d;/^$/d')
    if [ -z "$MISSING_FORMS" ]; then
        echo "$CC_OUTPUT"
        error "Couldn't read the result of scribe-data cc"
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
elif [ "$ALLOW_DATA_DROP" = "true" ]; then
    DATA_CHECK_SUMMARY="Failed (${DATA_CHECK_FAILURES[*]}), but allowed with ALLOW_DATA_DROP"
    warning "Data checks failed (${DATA_CHECK_FAILURES[*]}), but the update continues as ALLOW_DATA_DROP is true"
else
    error "Data checks failed (${DATA_CHECK_FAILURES[*]}), so the update was stopped before converting the data"
    error "If the missing or dropped data is expected, run the update again with ALLOW_DATA_DROP=true"
    exit 1
fi

if [ "$DATA_DROP_CHECKED" != "true" ]; then
    DATA_CHECK_SUMMARY+=" (no previous log file, so the data drop check was skipped)"
fi

# MARK: Convert Filtered Data to SQLite

log "🗄️  Converting filtered data to SQLite format..."
scribe-data convert -if "$FILTERED_EXPORT_DIR" -lang $LANG_STRING -dt ${ALL_DATA_TYPES[*]} -ot sqlite || {
    error "Failed to convert filtered data to SQLite format"
    exit 1
}
success "Filtered data converted to SQLite successfully"

# MARK: Check SQLite

SQLITE_EXPORT_DIR="./scribe_data_sqlite_export"
if [ ! -d "$SQLITE_EXPORT_DIR" ]; then
    error "SQLite export directory not found: $SQLITE_EXPORT_DIR"
    exit 1
fi

SQLITE_FILES=$(find "$SQLITE_EXPORT_DIR" -name "*.sqlite" | wc -l)
if [ "$SQLITE_FILES" -eq 0 ]; then
    error "No SQLite files found in $SQLITE_EXPORT_DIR"
    exit 1
fi
log "Found $SQLITE_FILES SQLite files to copy"

# MARK: To Packs

cd "$PROJECT_ROOT"
mkdir -p "$PACKS_DIR"
log "📁 Copying SQLite files to server..."
cp -f "$TEMP_DIR/scribe_data_sqlite_export"/*.sqlite "$PACKS_DIR/" || {
    error "Failed to copy SQLite files to $PACKS_DIR"
    exit 1
}

log "Copied files:"
ls -la "$PACKS_DIR"/*.sqlite | while read -r line; do
    log "  ✅ $line"
done
success "SQLite files copied successfully"

# MARK: To Contracts

# The API serves the contracts, so the exported contracts replace the server's contracts.
# Note: Contracts are copied to a new directory first so a failed copy doesn't remove the current ones.
SERVER_CONTRACTS_DIR="./contracts"
log "📜 Copying data contracts to server..."
rm -rf "$SERVER_CONTRACTS_DIR.new"
mkdir -p "$SERVER_CONTRACTS_DIR.new"
cp -f "$TEMP_DIR/$CONTRACTS_DIR"/*.yaml "$SERVER_CONTRACTS_DIR.new/" || {
    error "Failed to copy data contracts to $SERVER_CONTRACTS_DIR"
    rm -rf "$SERVER_CONTRACTS_DIR.new"
    exit 1
}
rm -rf "$SERVER_CONTRACTS_DIR"
mv "$SERVER_CONTRACTS_DIR.new" "$SERVER_CONTRACTS_DIR"

CONTRACT_FILES=$(find "$SERVER_CONTRACTS_DIR" -name "*.yaml" | wc -l | tr -d ' ')
success "Copied $CONTRACT_FILES data contracts to $SERVER_CONTRACTS_DIR"

# MARK: Migration

if [ "$SKIP_MIGRATION" != "true" ]; then
    log "🔄 Running database migration..."
    make migrate || {
        error "Migration failed"
        exit 1
    }
    success "Database migration completed successfully"
else
    log "⏭️ Skipping migration (running in CI/CD)"
fi

# MARK: Finish

log "🧹 Deactivating virtual environment..."
deactivate
success "Virtual environment deactivated"

END_TIME=$(date '+%Y-%m-%d %H:%M:%S')
DURATION_SECONDS=$(( $(date +%s) - START_EPOCH ))
success "✨ Scribe-Data update process completed successfully at $END_TIME"

log "📊 Update Summary:"
log "  • Scribe-Data: ${SCRIBE_DATA_VERSION:-latest} (PyPI)"
log "  • Virtual Environment: Reused or created at $VENV_DIR"
log "  • Dependencies: Installed"
log "  • Languages processed: ${#TARGET_LANGUAGES[@]} (${TARGET_LANGUAGES[*]})"
log "  • Data types processed: ${#ALL_DATA_TYPES[@]} (${ALL_DATA_TYPES[*]})"
log "  • Total dump combinations: $TOTAL_COMBINATIONS"
log "  • Profanity languages: ${PROFANITY_LANGUAGES[*]}"
log "  • Preposition languages: ${PREPOSITION_LANGUAGES[*]}"
log "  • Data Generation: Completed"
log "  • Data Checks: $DATA_CHECK_SUMMARY"
log "  • Contracts: Exported fresh from Scribe-Data ($CONTRACT_FILES copied to $SERVER_CONTRACTS_DIR)"
log "  • SQLite Conversion: Completed"
log "  • Files Copied: $SQLITE_FILES files"
log "  • Migration: Completed"
log "  • Duration: $((DURATION_SECONDS / 60))m $((DURATION_SECONDS % 60))s"
log "  • Log file: $LOG_FILE"

# MARK: Export Stats to GitHub Actions

# This checks if we are running in GitHub Actions and writes the variables.
if [ -n "$GITHUB_OUTPUT" ]; then
    echo "Exporting stats to GitHub Output..."
    echo "LANG_COUNT=${#TARGET_LANGUAGES[@]}" >> "$GITHUB_OUTPUT"
    echo "LANG_LIST=${TARGET_LANGUAGES[*]}" >> "$GITHUB_OUTPUT"
    echo "TYPES_COUNT=${#ALL_DATA_TYPES[@]}" >> "$GITHUB_OUTPUT"
    echo "TYPES_LIST=${ALL_DATA_TYPES[*]}" >> "$GITHUB_OUTPUT"
    echo "SQLITE_COUNT=$SQLITE_FILES" >> "$GITHUB_OUTPUT"
    echo "DURATION_SECONDS=$DURATION_SECONDS" >> "$GITHUB_OUTPUT"
fi

echo
success "🎉 Scribe-Data has been updated and migrated to MariaDB!"
echo
log "Next steps:"
log "  • Restart your server if needed"
log "  • Test the /data-version/:language_iso endpoints"
log "  • Check the log file for detailed information: $LOG_FILE"
