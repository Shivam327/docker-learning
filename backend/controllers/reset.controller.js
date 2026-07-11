import { clearFiles } from "../service/database.service.js";

import { deleteFromS3, listS3Objects } from "../service/storage.service.js";

import { clearLocalStorage } from "../service/local-storage.service.js";

export async function resetSystem(req, res) {
  try {
    const db = req.app.locals.db;

    const s3 = req.app.locals.s3;

    const bucket = req.app.locals.bucket;

    // 1. Clear database

    await clearFiles(db);

    // 2. Clear local files

    await clearLocalStorage();

    // 3. Clear S3 bucket

    const objects = await listS3Objects({
      s3,
      bucket,
    });

    for (const object of objects) {
      await deleteFromS3({
        s3,
        bucket,
        filename: object.Key,
      });
    }

    res.json({
      message: "Database, local storage and S3 storage cleared",
    });
  } catch (error) {
    console.error("Reset error:", error);

    res.status(500).json({
      error: error.message,
    });
  }
}
