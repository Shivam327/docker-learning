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

  await dbClient.query(`
    CREATE TABLE IF NOT EXISTS uploaded_files (
      id SERIAL PRIMARY KEY,
      filename TEXT NOT NULL,
      storage_provider  TEXT NOT NULL,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
    )
  `);

  return dbClient;
}
