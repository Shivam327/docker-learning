import { setInterval } from "node:timers";

console.log("🚀 Upload Worker Started");

setInterval(() => {
  console.log("Worker heartbeat...");
}, 5000);
