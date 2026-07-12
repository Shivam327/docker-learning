export async function getNextJob(db) {
  const data = db.query(`
    SELECT *
FROM upload_jobs
WHERE status = 'QUEUED'
ORDER BY created_at
LIMIT 1
    `);
  console.log(data.rows);
  return data.rows;
}
function markRunning() {}
function markCompleted() {}
function markFailed() {}
