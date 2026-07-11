import { Router } from "express";

import { listFiles, downloadFile } from "../controllers/files.controller.js";

const router = Router();

// GET all files
router.get("/", listFiles);

// Download file
router.get("/download/:filename", downloadFile);

export default router;

//
//
// // GET: List Files
// app.get("/api/files", async (req, res) => {
//   try {
//     const result = getAllFiles()
//     res.json(result.rows);
//   } catch (err) {
//     res.status(500).json({ error: err.message });
//   }
// });

// // GET: Download / View File
// app.get("/api/download/:filename", async (req, res) => {
//   const targetFile = req.params.filename;
//   const activeStorageType = req.query.storageType || "local";

//   console.log(
//     `📥 Download Request for: ${targetFile} (Source: ${activeStorageType})`,
//   );

//   try {
//     if (activeStorageType === "s3") {
//       console.log(
//         `☁️ Streaming '${targetFile}' from S3 bucket '${bucketName}'...`,
//       );

//       const response = await s3Client.send(
//         new GetObjectCommand({
//           Bucket: bucketName,
//           Key: targetFile,
//         }),
//       );

//       res.setHeader(
//         "Content-Type",
//         response.ContentType || "application/octet-stream",
//       );
//       res.setHeader(
//         "Content-Disposition",
//         `attachment; filename="${targetFile}"`,
//       );
//       return response.Body.pipe(res);
//     }

//     // Local Download Logic
//     const filePath = path.join(uploadDir, targetFile);
//     if (fs.existsSync(filePath)) {
//       console.log(`📦 Streaming '${targetFile}' from Local Disk...`);
//       return res.download(filePath);
//     } else {
//       console.log(`❌ File '${targetFile}' not found on local disk.`);
//       return res
//         .status(404)
//         .json({ error: "File not found on local storage." });
//     }
//   } catch (err) {
//     console.error("Download Error:", err.message);
//     if (!res.headersSent) {
//       if (err.name === "NoSuchKey")
//         return res.status(404).json({ error: "File not found in S3." });
//       return res.status(500).json({ error: "Could not retrieve file." });
//     }
//   }
// });
