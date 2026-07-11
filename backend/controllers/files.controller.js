import { getAllFiles } from "../service/database.service.js";

import { downloadFromS3 } from "../service/storage.service.js";

import { downloadFromLocal } from "../service/local-storage.service.js";

import fs from "fs";

export async function listFiles(req, res) {
  try {
    const db = req.app.locals.db;

    const files = await getAllFiles(db);

    res.json(files);
  } catch (error) {
    console.error(error);

    res.status(500).json({
      error: error.message,
    });
  }
}

export async function downloadFile(req, res) {
  const filename = req.params.filename;

  const storageType = req.query.storageType || "local";

  try {
    // Download from MinIO / S3
    if (storageType === "s3") {
      const s3 = req.app.locals.s3;
      const bucket = req.app.locals.bucket;

      const response = await downloadFromS3({
        s3,
        bucket,
        filename,
      });

      res.setHeader(
        "Content-Type",
        response.ContentType || "application/octet-stream",
      );

      res.setHeader(
        "Content-Disposition",
        `attachment; filename="${filename}"`,
      );

      return response.Body.pipe(res);
    }

    // Download from local storage

    const filePath = await downloadFromLocal(filename);

    if (!fs.existsSync(filePath)) {
      return res.status(404).json({
        error: "File not found",
      });
    }

    res.setHeader("Content-Disposition", `attachment; filename="${filename}"`);

    return res.sendFile(filePath);
  } catch (error) {
    console.error("Download error:", error);

    res.status(500).json({
      error: error.message,
    });
  }
}
