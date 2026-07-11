import { Router } from "express";

import upload from "../middleware/upload.js";

import { uploadFile } from "../controllers/upload.controller.js";

const router = Router();

router.post("/", upload.single("file"), uploadFile);

export default router;
// // POST: Upload File
// app.post("/api/upload", upload.single("file"), async (req, res) => {
//   if (!req.file) return res.status(400).json({ error: "No file uploaded." });

//   try {
//     const fileName = req.file.originalname;
//     const activeStorageType =
//       req.headers["x-storage-type"] || req.body.storageType || "local";

//     console.log(`📤 Uploading: ${fileName} to ${activeStorageType}`);

//     if (activeStorageType === "s3") {
//       // Use the Upload class for robust S3 interactions
//       const parallelUpload = new Upload({
//         client: s3Client,
//         params: {
//           Bucket: bucketName,
//           Key: fileName,
//           Body: req.file.buffer, // Perfectly handles the MemoryStorage buffer
//           ContentType: req.file.mimetype,
//         },
//       });

//       await parallelUpload.done();
//     } else {
//       // Local Path: Persist buffer to disk
//       const filePath = path.join(uploadDir, fileName);
//       await fs.promises.writeFile(filePath, req.file.buffer);
//     }

//     // Database Persistence

//     res.json({ status: "Success", mode: activeStorageType });
//   } catch (err) {
//     console.error("Upload Error:", err);
//     res.status(500).json({ error: err.message });
//   }
// });
