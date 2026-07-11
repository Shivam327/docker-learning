import { Router } from "express";

import { resetSystem } from "../controllers/reset.controller.js";

const router = Router();

router.delete("/", resetSystem);

export default router;
