import { uploadToS3 } from "../service/storage.service.js";
import { uploadToLocal } from "../service/local-storage.service.js";
import { createFileRecord } from "../service/database.service.js";

export async function uploadFile(req, res) {
  if (!req.file) {
    return res.status(400).json({
      error: "No file uploaded",
    });
  }

  try {
    const db = req.app.locals.db;
    const s3 = req.app.locals.s3;
    const bucket = req.app.locals.bucket;

    const storageType =
      req.headers["x-storage-type"] || req.body.storageType || "local";

    const filename = req.file.originalname;

    console.log(`📤 Uploading ${filename} using ${storageType}`);

    if (storageType === "s3") {
      await uploadToS3({
        s3,
        bucket,
        file: req.file,
      });
    } else {
      await uploadToLocal(req.file);
    }

    await createFileRecord(db, filename, storageType);

    res.json({
      status: "Success",
      filename,
      storage: storageType,
    });
  } catch (error) {
    console.error("Upload error:", error);

    res.status(500).json({
      error: error.message,
    });
  }
}
