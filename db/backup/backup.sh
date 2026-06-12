#!/bin/bash

# ==========================================
# Database Backup Script
# ==========================================

# ==========================================
# 1. Configuration Check
# ==========================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/backup_config"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "CRITICAL ERROR: Configuration file not found at $CONFIG_FILE"
    exit 1
fi

# Load variables and arrays from config
source "$CONFIG_FILE"

# Ensure the target backup directory exists
mkdir -p "$BACKUP_DIR"

TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
ZIP_FILE="$BACKUP_DIR/full_backup_${TIMESTAMP}.zip"

# ==========================================
# 2. Dependency Check
# ==========================================
echo "Starting backup v1.3.0 at $(date)"
echo "Target directory: $BACKUP_DIR"

DEPENDENCIES=("pg_dump" "zip" "curl" "awk" "wc" "du")
for cmd in "${DEPENDENCIES[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "CRITICAL ERROR: Required command '$cmd' is missing."
        exit 1
    fi
done

# ==========================================
# 3. Phase 1: Dump & Zip 
# ==========================================
BACKUP_READY=false

for ((attempt=1; attempt<=DUMP_MAX_RETRIES; attempt++)); do
    echo "--- Dump Attempt $attempt of $DUMP_MAX_RETRIES ---"
    ALL_DUMPS_SUCCESS=true
    TOTAL_RAW_BYTES=0

    for DB in "${DATABASES[@]}"; do
        echo "  -> Dumping $DB..."
        SQL_FILE="$BACKUP_DIR/${DB}_${TIMESTAMP}.sql"
        
        pg_dump -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" "$DB" > "$SQL_FILE"

        if [ $? -ne 0 ]; then
            echo "  -> ERROR: Failed to dump $DB."
            ALL_DUMPS_SUCCESS=false
            break 
        fi
        
        DB_BYTES=$(wc -c < "$SQL_FILE")
        DB_HR=$(du -sh "$SQL_FILE" | awk '{print $1}')
        TOTAL_RAW_BYTES=$((TOTAL_RAW_BYTES + DB_BYTES))
        
        echo "  -> SUCCESS: $DB size is $DB_HR"
    done

    if [ "$ALL_DUMPS_SUCCESS" = true ]; then
        echo "  -> Encrypting and zipping..."
        
        zip -P "$ZIPPASSWORD" -9 -j "$ZIP_FILE" "$BACKUP_DIR"/*_"${TIMESTAMP}".sql
        
        if [ $? -eq 0 ]; then
            echo "  -> Deleting raw .sql files..."
            rm -f "$BACKUP_DIR"/*_"${TIMESTAMP}".sql
            echo "  -> Zip successful and secured: $ZIP_FILE"
            BACKUP_READY=true
            break 
        fi
    fi

    rm -f "$BACKUP_DIR"/*_"${TIMESTAMP}".sql
    
    if [ $attempt -lt $DUMP_MAX_RETRIES ]; then
        echo "  -> Restarting in $DUMP_RETRY_DELAY seconds..."
        sleep $DUMP_RETRY_DELAY
    fi
done

if [ "$BACKUP_READY" = false ]; then
    echo "CRITICAL: Backup failed. Aborting."
    unset PGPASSWORD
    exit 1
fi

# ==========================================
# 4. Phase 2: Upload 
# ==========================================
UPLOAD_SUCCESS=false

if [ "$LOCAL_ONLY" = true ]; then
    echo "--- Upload Phase Skipped (LOCAL_ONLY flag is true) ---"
else
    for ((i=1; i<=UPLOAD_MAX_RETRIES; i++)); do
        echo "--- Upload Attempt $i ---"
        
        HTTP_CODE=$(curl -s -S -f -w "%{http_code}" -X POST -F "file=@$ZIP_FILE" "$UPLOAD_URL" -o /dev/null)

        if [[ "$HTTP_CODE" -eq 200 || "$HTTP_CODE" -eq 201 || "$HTTP_CODE" -eq 204 ]]; then
            echo "  -> Upload successful!"
            UPLOAD_SUCCESS=true
            break
        else
            sleep $UPLOAD_RETRY_DELAY
        fi
    done
fi

# ==========================================
# 5. Cleanup
# ==========================================
if [ "$LOCAL_ONLY" = false ] && [ "$UPLOAD_SUCCESS" = true ]; then
    echo "Cleaning up local zip file..."
    rm -f "$ZIP_FILE"
fi

unset PGPASSWORD
echo "Finished at $(date)"
echo "========================================"