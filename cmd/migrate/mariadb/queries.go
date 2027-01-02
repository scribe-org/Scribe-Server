// SPDX-License-Identifier: GPL-3.0-or-later

// Package mariadb provides logic for executing SQL queries and migrating tables from SQLite.
package mariadb

import (
	"database/sql"
	"fmt"
	"log"
	"strings"

	"github.com/scribe-org/scribe-server/cmd/migrate/schema"
	"github.com/scribe-org/scribe-server/cmd/migrate/types"
	"golang.org/x/text/cases"
	"golang.org/x/text/language"
)

// MARK: Batch Execution

// ExecuteBatch executes a batch of SQL statements.
func ExecuteBatch(stmt *sql.Stmt, batch [][]interface{}) error {
	for _, values := range batch {
		if _, err := stmt.Exec(values...); err != nil {
			return err
		}
	}
	return nil
}

// MARK: Table Naming

// generateMariaTableName creates the MariaDB table name with proper capitalization and suffixes.
func generateMariaTableName(langCode, tableName string) string {
	// Remove sqlite_ prefix if present.
	cleanTableName := strings.TrimPrefix(tableName, "sqlite_")

	// Special handling for TranslationData tables.
	// Table names follow the pattern: {target}_translations_from_{source}
	// e.g. bn_translations_from_de -> TranslationDataBNFromDE
	if langCode == "TranslationData" {
		parts := strings.Split(cleanTableName, "_")
		if len(parts) == 4 && parts[1] == "translations" && parts[2] == "from" {
			target := strings.ToUpper(parts[0])
			source := strings.ToUpper(parts[3])
			return "TranslationData" + target + "From" + source
		}
		// Fallback: strip underscores and title-case.
		caser := cases.Title(language.English)
		return "TranslationData" + caser.String(strings.ReplaceAll(cleanTableName, "_", ""))
	}

	// For language data tables, capitalize table name and add Scribe suffix:
	// ENLanguageData + nouns -> ENLanguageDataNounsScribe
	caser := cases.Title(language.English)
	cleanTableName = caser.String(strings.ReplaceAll(cleanTableName, "_", ""))
	return langCode + cleanTableName + "Scribe"
}

// MARK: Migration Core

// MigrateTable migrates a single table from SQLite to MariaDB.
func MigrateTable(sqlite *sql.DB, mariaDB *sql.DB, langCode, tableName string) error {
	log.Printf("Migrating table %s for language %s", tableName, langCode)

	// Get table schema.
	tableSchema, err := schema.GetTableSchema(sqlite, tableName)
	if err != nil {
		return fmt.Errorf("failed to get schema: %v", err)
	}

	// Generate table names.
	// The new data is added to a new table, so that the API keeps serving the current table until the new one is complete.
	mariaTableName := generateMariaTableName(langCode, tableName)
	newTableName := mariaTableName + "New"
	backupTableName := mariaTableName + "Old"

	exists, err := tableExists(mariaDB, mariaTableName)
	if err != nil {
		return fmt.Errorf("failed to check table existence: %v", err)
	}

	// Drop a new table that was left by a migration that didn't finish.
	if err := dropTable(mariaDB, newTableName); err != nil {
		return fmt.Errorf("failed to drop the leftover new table: %v", err)
	}

	createSQL := schema.GenerateCreateTableSQL(newTableName, tableSchema)
	if _, err := mariaDB.Exec(createSQL); err != nil {
		return fmt.Errorf("failed to create table: %v", err)
	}

	if err := fillNewTable(sqlite, mariaDB, tableSchema, tableName, newTableName); err != nil {
		cleanUpNewTable(mariaDB, newTableName)
		return err
	}

	if err := replaceTable(mariaDB, mariaTableName, newTableName, backupTableName, exists); err != nil {
		cleanUpNewTable(mariaDB, newTableName)
		return err
	}

	// The new table is now served, so the previous data is no longer needed.
	if exists {
		if err := dropTable(mariaDB, backupTableName); err != nil {
			log.Printf("Warning: Failed to drop backup table %s: %v", backupTableName, err)
		} else {
			log.Printf("Backup table %s dropped successfully", backupTableName)
		}
	}

	return nil
}

// fillNewTable copies the data to the new table and checks that it has rows.
func fillNewTable(sqlite *sql.DB, mariaDB *sql.DB, tableSchema *types.TableSchema, srcTable, newTableName string) error {
	if err := performDataMigration(sqlite, mariaDB, tableSchema, srcTable, newTableName); err != nil {
		return fmt.Errorf("failed to migrate data: %v", err)
	}

	// A table without rows means that the data is broken, so it shouldn't replace the current table.
	var rowCount int
	if err := mariaDB.QueryRow(fmt.Sprintf("SELECT COUNT(*) FROM `%s`", newTableName)).Scan(&rowCount); err != nil {
		return fmt.Errorf("failed to count the rows of the new table: %v", err)
	}
	if rowCount == 0 {
		return fmt.Errorf("the new data for %s has no rows, so the current table was kept", srcTable)
	}

	return nil
}

// replaceTable makes the new table the one that's served.
// RENAME TABLE renames all of its tables at once, so the API always serves either the current or the new table.
func replaceTable(mariaDB *sql.DB, mariaTableName, newTableName, backupTableName string, exists bool) error {
	rename := fmt.Sprintf("RENAME TABLE `%s` TO `%s`", newTableName, mariaTableName)
	if exists {
		// Drop a backup table that was left by a migration that didn't finish.
		if err := dropTable(mariaDB, backupTableName); err != nil {
			return fmt.Errorf("failed to drop the leftover backup table: %v", err)
		}
		rename = fmt.Sprintf("RENAME TABLE `%s` TO `%s`, `%s` TO `%s`", mariaTableName, backupTableName, newTableName, mariaTableName)
	}

	if _, err := mariaDB.Exec(rename); err != nil {
		return fmt.Errorf("failed to replace the table: %v", err)
	}
	return nil
}

// cleanUpNewTable drops a new table that won't be served, as the current table was kept.
func cleanUpNewTable(mariaDB *sql.DB, newTableName string) {
	if err := dropTable(mariaDB, newTableName); err != nil {
		log.Printf("Warning: Failed to drop new table %s: %v", newTableName, err)
	}
}

// dropTable drops a table if it exists.
func dropTable(mariaDB *sql.DB, tableName string) error {
	_, err := mariaDB.Exec(fmt.Sprintf("DROP TABLE IF EXISTS `%s`", tableName))
	return err
}

// MARK: Table Check

// tableExists checks if a table exists in the MariaDB database.
func tableExists(db *sql.DB, tableName string) (bool, error) {
	var exists int
	query := "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = ?"
	err := db.QueryRow(query, tableName).Scan(&exists)
	if err != nil {
		return false, err
	}
	return exists > 0, nil
}

// MARK: Data Migration

// performDataMigration handles the actual data transfer between databases.
func performDataMigration(sqlite *sql.DB, mariaDB *sql.DB, schema *types.TableSchema, srcTable, destTable string) error {
	columns := "`" + strings.Join(schema.ColumnNames, "`, `") + "`"
	rows, err := sqlite.Query(fmt.Sprintf("SELECT %s FROM `%s`", columns, srcTable))
	if err != nil {
		return fmt.Errorf("failed to select data: %v", err)
	}
	defer rows.Close()

	tx, err := mariaDB.Begin()
	if err != nil {
		return fmt.Errorf("failed to start transaction: %v", err)
	}

	// Set up defer to rollback on error, but we'll commit explicitly on success.
	var committed bool
	defer func() {
		if !committed {
			if err := tx.Rollback(); err != nil {
				log.Printf("Error rolling back transaction: %v", err)
			}
		}
	}()

	placeholders := strings.Repeat("?,", len(schema.ColumnNames))
	placeholders = placeholders[:len(placeholders)-1]
	stmt, err := tx.Prepare(fmt.Sprintf("INSERT IGNORE INTO `%s` (%s) VALUES (%s)",
		destTable, columns, placeholders))
	if err != nil {
		return fmt.Errorf("failed to prepare statement: %v", err)
	}
	defer stmt.Close()

	if err := processBatches(rows, stmt, schema.ColumnNames, destTable); err != nil {
		return err
	}

	// Commit the transaction.
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("failed to commit transaction: %v", err)
	}
	committed = true

	return nil
}

// MARK: Batch Processing

// batchSize is the number of rows that are inserted per batch.
// We are adding here so that tests can use the batches.
var batchSize = 5000

// processBatches handles processing rows in batches.
func processBatches(rows *sql.Rows, stmt *sql.Stmt, columnNames []string, tableName string) error {
	batch := make([][]interface{}, 0, batchSize)
	count := 0

	for rows.Next() {
		scanArgs := make([]interface{}, len(columnNames))
		for i := range scanArgs {
			var value interface{}
			scanArgs[i] = &value
		}

		if err := rows.Scan(scanArgs...); err != nil {
			return fmt.Errorf("failed to scan row: %v", err)
		}

		values := make([]interface{}, len(scanArgs))
		for i, arg := range scanArgs {
			values[i] = *arg.(*interface{})
		}

		batch = append(batch, values)

		// Execute batch insert when batch is full.
		if len(batch) >= batchSize {
			if err := ExecuteBatch(stmt, batch); err != nil {
				return fmt.Errorf("failed to execute batch: %v", err)
			}
			count += len(batch)
			batch = batch[:0] // clear batch
			log.Printf("Migrated %d rows for table %s", count, tableName)
		}
	}

	// Insert remaining rows.
	if len(batch) > 0 {
		if err := ExecuteBatch(stmt, batch); err != nil {
			return fmt.Errorf("failed to execute final batch: %v", err)
		}
		count += len(batch)
	}

	if err := rows.Err(); err != nil {
		return fmt.Errorf("error iterating rows: %v", err)
	}

	log.Printf("Completed migration of %d rows for table %s", count, tableName)
	return nil
}
