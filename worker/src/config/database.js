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

  return dbClient;
}
