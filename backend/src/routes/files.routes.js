import { Router } from "express";

import { listFiles, downloadFile } from "../controllers/files.controller.js";

const router = Router();

// GET all files
router.get("/", listFiles);

// Download file
router.get("/download/:filename", downloadFile);

export default router;
