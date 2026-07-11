import fs from "fs/promises";
import path from "path";
import { fileURLToPath } from "url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const uploadDir = path.join(__dirname, "../uploads");

export async function uploadToLocal(file) {
  await fs.mkdir(uploadDir, {
    recursive: true,
  });

  const filePath = path.join(uploadDir, file.originalname);

  await fs.writeFile(filePath, file.buffer);

  return file.originalname;
}

export async function downloadFromLocal(filename) {
  return path.join(uploadDir, filename);
}

export async function deleteFromLocal(filename) {
  const filePath = path.join(uploadDir, filename);

  try {
    await fs.unlink(filePath);
  } catch (error) {
    // ignore missing files

    if (error.code !== "ENOENT") {
      throw error;
    }
  }
}

export async function listLocalFiles() {
  try {
    return await fs.readdir(uploadDir);
  } catch (error) {
    if (error.code === "ENOENT") {
      return [];
    }

    throw error;
  }
}

export async function clearLocalStorage() {
  const files = await listLocalFiles();

  for (const file of files) {
    await deleteFromLocal(file);
  }
}
