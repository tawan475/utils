#!/bin/bash

# ==========================================
# Database Restore Script
# ==========================================

# ==========================================
# 1. Inputs & Configuration
# ==========================================
ZIP_FILE="$1"
ZIP_PASS=""
FORCE=false

for arg in "$@"; do
    if [[ "$arg" == "-f" || "$arg" == "--force" ]]; then
        FORCE=true
    elif [[ "$arg" != "$1" && "$arg" != "-f" && "$arg" != "--force" ]]; then
        ZIP_PASS="$arg"
    fi
done

if [ -z "$ZIP_FILE" ]; then
    echo "Usage: ./restore.sh <zip_file> [password] [-f|--force]"
    exit 1
fi

if [ ! -f "$ZIP_FILE" ]; then
    echo "CRITICAL ERROR: File '$ZIP_FILE' does not exist."
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/backup_config"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "CRITICAL ERROR: Configuration file not found at $CONFIG_FILE"
    exit 1
fi
source "$CONFIG_FILE"

# ==========================================
# 2. Dependency Check & Connection Test
# ==========================================
DEPENDENCIES=("psql" "unzip" "sed" "grep")
for cmd in "${DEPENDENCIES[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "CRITICAL ERROR: Required command '$cmd' is missing."
        exit 1
    fi
done

echo "Testing database connection..."
psql -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" -d postgres -c "SELECT 1;" > /dev/null 2>&1
if [ $? -ne 0 ]; then
    echo "CRITICAL ERROR: Failed to connect to PostgreSQL server."
    exit 1
fi
echo "  -> Connection valid."

# ==========================================
# 3. Unzip Files
# ==========================================
TEMP_DIR="$SCRIPT_DIR/temp_restore_$(date +%s)"
mkdir -p "$TEMP_DIR"

echo "Extracting backup archive..."
if [ -n "$ZIP_PASS" ]; then
    unzip -P "$ZIP_PASS" -q "$ZIP_FILE" -d "$TEMP_DIR"
else
    unzip -q "$ZIP_FILE" -d "$TEMP_DIR"
fi

if [ $? -ne 0 ]; then
    echo "ERROR: Failed to extract zip file. Check your password or file integrity."
    rm -rf "$TEMP_DIR"
    exit 1
fi

# ==========================================
# 4. Pre-Flight Check (Global Confirmation)
# ==========================================
echo "Scanning for existing databases..."
EXISTING_DBS=()

for SQL_FILE in "$TEMP_DIR"/*.sql; do
    # Ensure there are actually SQL files in the directory
    [ -e "$SQL_FILE" ] || { echo "No SQL files found in the archive."; rm -rf "$TEMP_DIR"; exit 1; }

    FILENAME=$(basename "$SQL_FILE")
    DB_NAME=$(echo "$FILENAME" | sed -E 's/_[0-9]{8}_[0-9]{6}\.sql$//')

    MATCH_COUNT=$(psql -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" -d postgres -tAc "SELECT count(*) FROM pg_database WHERE lower(datname) = lower('$DB_NAME');" 2>/dev/null)

    if [ "$MATCH_COUNT" -ge 1 ]; then
        EXISTING_DBS+=("$DB_NAME")
    fi
done

# If any databases exist, ask for confirmation ONCE
if [ ${#EXISTING_DBS[@]} -gt 0 ] && [ "$FORCE" = false ]; then
    echo "----------------------------------------"
    echo "WARNING: The following databases already exist and WILL BE OVERWRITTEN:"
    for db in "${EXISTING_DBS[@]}"; do
        echo "  - $db"
    done
    echo "----------------------------------------"
    read -p "Type 'REPLACE DATA' to drop and overwrite them: " CONFIRMATION
    
    if [ "$CONFIRMATION" != "REPLACE DATA" ]; then
        echo "Restore aborted by user. Cleaning up..."
        rm -rf "$TEMP_DIR"
        exit 0
    fi
    echo "Confirmation accepted. Proceeding with bulk restore..."
fi

# ==========================================
# 5. Database Restore Execution (Uninterrupted)
# ==========================================
for SQL_FILE in "$TEMP_DIR"/*.sql; do
    FILENAME=$(basename "$SQL_FILE")
    DB_NAME=$(echo "$FILENAME" | sed -E 's/_[0-9]{8}_[0-9]{6}\.sql$//')

    echo "----------------------------------------"
    echo "Processing Target: $DB_NAME"

    # Re-check existence quietly to determine if we need to drop it first
    MATCH_COUNT=$(psql -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" -d postgres -tAc "SELECT count(*) FROM pg_database WHERE lower(datname) = lower('$DB_NAME');" 2>/dev/null)

    if [ "$MATCH_COUNT" -ge 1 ]; then
        echo "  -> Terminating active connections to $DB_NAME..."
        psql -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" -d postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB_NAME';" > /dev/null 2>&1

        echo "  -> Dropping existing database $DB_NAME..."
        dropdb -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" "$DB_NAME"
        
        if [ $? -ne 0 ]; then
            echo "  -> ERROR: Failed to drop $DB_NAME. Skipping restore for this DB."
            continue
        fi
    fi

    echo "  -> Creating empty database $DB_NAME..."
    createdb -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" "$DB_NAME"

    if [ $? -ne 0 ]; then
        echo "  -> ERROR: Failed to create $DB_NAME. Skipping restore."
        continue
    fi

    echo "  -> Restoring data to $DB_NAME..."
    psql -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" -d "$DB_NAME" -f "$SQL_FILE" > /dev/null

    if [ $? -eq 0 ]; then
        echo "  -> SUCCESS: $DB_NAME restored cleanly."
    else
        echo "  -> ERROR: Something went wrong while restoring $DB_NAME."
    fi
done

# ==========================================
# 6. Cleanup
# ==========================================
echo "----------------------------------------"
echo "Cleaning up temporary files..."
rm -rf "$TEMP_DIR"
unset PGPASSWORD
echo "Restore process complete!"