import { setInterval } from "node:timers";
import loadSecrets from "./config/vault.js";
import createDatabase from "./config/database.js";
import { getNextJob } from "./services/queue.service.js";

const secrets = await loadSecrets();
console.log("Vault secrets loaded");
console.log("Connecting to PostgreSQL...");
const db = await createDatabase(secrets);

console.log("🚀 Upload Worker Started");

setInterval(() => {
  console.log("Worker heartbeat...");
  getNextJob(db);
}, 5000);
