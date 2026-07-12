import app from "./src/app.js";

import loadSecrets from "./src/config/vault.js";

import createDatabase from "./src/config/database.js";

import createS3 from "./src/config/s3.js";
const PORT = process.env.PORT || 3000;

async function startServer() {
  try {
    console.log("Loading secrets from Vault...");

    const secrets = await loadSecrets();

    console.log("Vault secrets loaded");

    console.log("Connecting to PostgreSQL...");

    const db = await createDatabase(secrets);

    console.log("PostgreSQL ready");

    console.log("☁️ Connecting to MinIO/S3...");

    const { s3, bucketName } = await createS3(secrets);

    console.log("S3 ready");

    app.locals.db = db;

    app.locals.s3 = s3;

    app.locals.bucket = bucketName;

    app.listen(PORT, () => {
      console.log(`🚀 Backend running on port ${PORT}`);
    });
  } catch (error) {
    console.error("❌ Server startup failed:", error);
    process.exit(1);
  }
}

startServer();
