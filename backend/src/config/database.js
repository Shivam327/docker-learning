import { Client } from "pg";

export default async function createDatabase(secrets) {
  const dbClient = new Client({
    host: process.env.DB_HOST,

    user: secrets.DB_USER,

    password: secrets.DB_PASSWORD,

    database: secrets.DB_NAME,

    port: Number(secrets.DB_PORT),
  });

  try {
    await dbClient.connect();

    console.log("✅ Connected successfully to Postgres!");
  } catch (err) {
    console.error("❌ Postgres Connection Failed:", err.message);

    throw err;
  }

  console.log(`\nCreating uploaded_files Table`);
  await dbClient.query(`
    CREATE TABLE IF NOT EXISTS uploaded_files (
      id SERIAL PRIMARY KEY,
      filename TEXT NOT NULL,
      status TEXT NOT NULL,
      storage_provider  TEXT NOT NULL,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
      completed_at TIMESTAMP 
    )
  `);

  console.log(`\nCreating upload_jobs Table`);
  await dbClient.query(`
    CREATE TABLE IF NOT EXISTS upload_jobs (
    id SERIAL PRIMARY KEY,
    job_type VARCHAR(50) NOT NULL,
    payload JSONB NOT NULL,
    status VARCHAR(20) NOT NULL DEFAULT 'QUEUED',
    attempts INTEGER DEFAULT 0,
    error TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    started_at TIMESTAMP,
    completed_at TIMESTAMP
);
    `);

  return dbClient;
}
