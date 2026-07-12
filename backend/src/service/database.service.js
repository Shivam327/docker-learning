/**
 * Save uploaded file metadata
 */
export async function createFileRecord(db, filename, type) {
  await db.query(
    `
    INSERT INTO uploaded_files
    (
      filename,
      storage_provider 
    )
    VALUES
    ($1,$2)
    `,
    [filename, type],
  );
}

/**
 * Get all uploaded files
 */
export async function getAllFiles(db) {
  const result = await db.query(
    `
    SELECT *
    FROM uploaded_files
    ORDER BY created_at DESC
    `,
  );

  return result.rows;
}

/**
 * Remove all file records
 */
export async function clearFiles(db) {
  await db.query(
    `
    TRUNCATE TABLE uploaded_files
    RESTART IDENTITY
    `,
  );
}
