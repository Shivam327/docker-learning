import express from "express";

import uploadRoutes from "./routes/upload.routes.js";
import filesRoutes from "./routes/files.routes.js";
import resetRoutes from "./routes/reset.routes.js";

const app = express();

app.use(express.json());

app.use("/api/upload", uploadRoutes);

app.use("/api/files", filesRoutes);

app.use("/api/reset", resetRoutes);

app.get("/health", (req, res) => {
  res.status(200).json({
    status: "UP",
    service: "backend",
    uptime: process.uptime(),
    timestamp: new Date().toISOString(),
  });
});

export default app;
